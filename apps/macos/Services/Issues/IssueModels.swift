import Foundation

// Issues that need you, from every place you keep them: the forges (GitHub, GitLab, Gitea and Forgejo) and the trackers
// (Linear, Jira). Each source only translates its own answer into `TrackedIssue` (see IssueParsing.swift); the list,
// the filters, the saved views, the notice for a newly assigned issue and "Start session from issue" are one code for
// all of them. Foundation only, so it is tested on its own.

/// Where an issue lives.
enum IssueSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case github, gitlab, gitea, linear, jira

    var id: String { rawValue }

    /// The brand name, as the service writes it.
    var name: String {
        switch self {
        case .github: return "GitHub"
        case .gitlab: return "GitLab"
        case .gitea: return "Gitea"
        case .linear: return "Linear"
        case .jira: return "Jira"
        }
    }

    /// Where the brand icon comes from.
    var domain: String {
        switch self {
        case .github: return "github.com"
        case .gitlab: return "gitlab.com"
        case .gitea: return "gitea.com"
        case .linear: return "linear.app"
        case .jira: return "atlassian.com"
        }
    }

    /// A code host: its issues belong to a repository and close with "Closes #12" in a pull request there. A tracker's
    /// issues have a key of their own ("ENG-42") that the pull request names instead.
    var isForge: Bool {
        switch self {
        case .github, .gitlab, .gitea: return true
        case .linear, .jira: return false
        }
    }

    /// What the source can tell about your part in an issue. Linear and Jira have no search for "mentions me".
    var involvements: [IssueInvolvement] {
        switch self {
        case .github, .gitlab, .gitea: return IssueInvolvement.allCases
        case .linear, .jira: return [.assigned, .created]
        }
    }
}

/// Why an issue is in your list.
enum IssueInvolvement: String, Codable, CaseIterable, Identifiable, Sendable {
    case assigned, mentioned, created

    var id: String { rawValue }
}

enum IssueState: String, Codable, CaseIterable, Sendable {
    case open, closed
}

/// One issue in Nook's own shape.
struct TrackedIssue: Codable, Equatable, Identifiable, Sendable {
    var source: IssueSource
    /// The host it was read from: "github.com", "gitlab.example.com", "linear.app", "acme.atlassian.net".
    var host: String
    /// The repository ("owner/name", "group/sub/project") on a forge; the team or project key ("ENG") on a tracker.
    var container: String
    /// The number on a forge; nil on a tracker.
    var number: Int?
    /// The tracker's key ("ENG-42"); on a forge "#12".
    var key: String
    var title: String
    /// The description as the source wrote it (Markdown on the forges and Linear, plain text from Jira's document).
    var body: String
    var state: IssueState
    /// The source's own word for the state, when it has more than open and closed ("In Progress"); "" otherwise.
    var status: String = ""
    var labels: [String] = []
    var assignees: [String] = []
    var author: String = ""
    var url: String
    var created: Date?
    var updated: Date?
    var involvement: Set<IssueInvolvement> = []

    /// Stable across reads: the source, the host and the web address.
    var id: String { source.rawValue + "|" + url.lowercased() }

    /// How a person writes it: "owner/name#12", or the tracker's key.
    var reference: String {
        guard source.isForge, let number else { return key }
        return container + "#\(number)"
    }

    var isOpen: Bool { state == .open }
}

extension TrackedIssue {
    /// The same issue found by several searches (assigned and mentioned) once, with every reason it was found; the
    /// newest read of the rest wins. Keeps the order of first appearance.
    static func merged(_ issues: [TrackedIssue]) -> [TrackedIssue] {
        var order: [String] = []
        var byID: [String: TrackedIssue] = [:]
        for issue in issues {
            if var known = byID[issue.id] {
                let reasons = known.involvement.union(issue.involvement)
                if (issue.updated ?? .distantPast) >= (known.updated ?? .distantPast) { known = issue }
                known.involvement = reasons
                byID[issue.id] = known
            } else {
                order.append(issue.id)
                byID[issue.id] = issue
            }
        }
        return order.compactMap { byID[$0] }
    }

    /// Open first, then the most recently changed.
    static func sorted(_ issues: [TrackedIssue]) -> [TrackedIssue] {
        issues.enumerated().sorted { a, b in
            if a.element.isOpen != b.element.isOpen { return a.element.isOpen }
            let left = a.element.updated ?? .distantPast, right = b.element.updated ?? .distantPast
            return left != right ? left > right : a.offset < b.offset
        }.map(\.element)
    }
}

// MARK: Filters and saved views

enum IssueStateFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case open, closed, all

    var id: String { rawValue }
}

/// What the Issues page shows: state, your part in it, where it lives, a label, an assignee and words to search for.
struct IssueFilter: Codable, Equatable, Sendable {
    var state: IssueStateFilter = .open
    /// nil: every reason.
    var involvement: IssueInvolvement?
    var source: IssueSource?
    /// A repository or tracker project (`TrackedIssue.container`); nil: all.
    var container: String?
    var label: String?
    var assignee: String?
    var search = ""

    /// Anything beyond the default (open issues of every kind).
    var isActive: Bool { self != IssueFilter() }

    func matches(_ issue: TrackedIssue) -> Bool {
        switch state {
        case .open: if !issue.isOpen { return false }
        case .closed: if issue.isOpen { return false }
        case .all: break
        }
        if let involvement, !issue.involvement.contains(involvement) { return false }
        if let source, issue.source != source { return false }
        if let container, issue.container.caseInsensitiveCompare(container) != .orderedSame { return false }
        if let label, !issue.labels.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) { return false }
        if let assignee, !issue.assignees.contains(where: { $0.caseInsensitiveCompare(assignee) == .orderedSame }) { return false }
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        if !words.isEmpty {
            let haystack = [issue.title, issue.reference, issue.container, issue.status, issue.author,
                            issue.labels.joined(separator: " "), issue.assignees.joined(separator: " ")]
                .joined(separator: " ").lowercased()
            if !words.allSatisfy({ haystack.contains($0) }) { return false }
        }
        return true
    }

    func apply(_ issues: [TrackedIssue]) -> [TrackedIssue] { issues.filter(matches) }
}

/// The choices the filter menus offer, from the issues there are: each value once, alphabetical.
struct IssueFacets: Equatable, Sendable {
    var sources: [IssueSource] = []
    var containers: [String] = []
    var labels: [String] = []
    var assignees: [String] = []

    init(_ issues: [TrackedIssue]) {
        func unique(_ values: [String]) -> [String] {
            var seen = Set<String>()
            return values.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        let present = Set(issues.map(\.source))
        sources = IssueSource.allCases.filter(present.contains)
        containers = unique(issues.map(\.container))
        labels = unique(issues.flatMap(\.labels))
        assignees = unique(issues.flatMap(\.assignees))
    }
}

/// A filter you keep under a name ("Bugs on Nook"), one click away on the Issues page.
struct IssueSavedView: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var filter: IssueFilter

    /// The views with `view` added, replacing one of the same name; empty names are refused.
    static func adding(_ view: IssueSavedView, to views: [IssueSavedView]) -> [IssueSavedView] {
        let name = view.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return views }
        var clean = view
        clean.name = name
        var result = views.filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
        result.append(clean)
        return result
    }
}

/// The issues per group the page shows, by where they live: the repository or tracker project, newest change first.
struct IssueGroup: Equatable, Identifiable, Sendable {
    var source: IssueSource
    var container: String
    var issues: [TrackedIssue]

    var id: String { source.rawValue + "|" + container.lowercased() }

    static func grouped(_ issues: [TrackedIssue]) -> [IssueGroup] {
        var order: [String] = []
        var groups: [String: IssueGroup] = [:]
        for issue in TrackedIssue.sorted(issues) {
            let key = issue.source.rawValue + "|" + issue.container.lowercased()
            if groups[key] == nil {
                order.append(key)
                groups[key] = IssueGroup(source: issue.source, container: issue.container, issues: [])
            }
            groups[key]?.issues.append(issue)
        }
        return order.compactMap { groups[$0] }
    }
}

// MARK: Newly assigned

/// Which issues were assigned to you since the last read, for the notice. The first read only learns what is there:
/// issues you already had are not news.
enum IssueAssignments {
    /// The open issues assigned to you in `current` that `known` did not have; nothing when `known` is nil (the first
    /// read), or when the source that lists them could not be read last time (`readable` leaves it out).
    static func newlyAssigned(_ current: [TrackedIssue], known: Set<String>?) -> [TrackedIssue] {
        guard let known else { return [] }
        return current.filter { $0.isOpen && $0.involvement.contains(.assigned) && !known.contains($0.id) }
    }

    /// What to remember after this read: the open issues assigned to you now, plus the remembered ones of sources that
    /// failed this time (so they do not come back as new when the source recovers).
    static func remembered(_ current: [TrackedIssue], known: Set<String>?, failedSources: Set<IssueSource>) -> Set<String> {
        var result = Set(current.filter { $0.isOpen && $0.involvement.contains(.assigned) }.map(\.id))
        for id in known ?? [] {
            guard let source = id.split(separator: "|").first.flatMap({ IssueSource(rawValue: String($0)) }),
                  failedSources.contains(source) else { continue }
            result.insert(id)
        }
        return result
    }
}
