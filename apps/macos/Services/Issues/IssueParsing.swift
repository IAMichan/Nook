import Foundation

// Each source's request and answer, as pure building and parsing: what to ask for issues you are assigned to, were
// mentioned in or created, and the answer in `TrackedIssue`s. The networking is in IssueSources.swift. Every parser
// returns nil for an answer it cannot read (an error page, another shape) and [] for an empty list, so a failed read is
// never mistaken for "no issues".

enum IssueDates {
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()
    /// Jira writes "2026-12-01T10:15:30.000+0100": milliseconds and an offset without a colon.
    private static let jira: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return formatter
    }()

    static func parse(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return fractional.date(from: text) ?? plain.date(from: text) ?? jira.date(from: text)
    }
}

private extension Dictionary where Key == String, Value == Any {
    func object(_ key: String) -> [String: Any] { self[key] as? [String: Any] ?? [:] }
    func list(_ key: String) -> [[String: Any]] { self[key] as? [[String: Any]] ?? [] }
    func text(_ key: String) -> String { self[key] as? String ?? "" }
}

private func jsonObject(_ data: Data) -> Any? { try? JSONSerialization.jsonObject(with: data) }

// MARK: GitHub

/// GitHub's issue search: `is:issue` with `assignee:@me`, `mentions:@me` or `author:@me`, newest change first, open and
/// recently closed together (the page's State filter picks).
enum GitHubIssues {
    static let perPage = 50

    static func query(_ involvement: IssueInvolvement) -> String {
        let who: String
        switch involvement {
        case .assigned: who = "assignee:@me"
        case .mentioned: who = "mentions:@me"
        case .created: who = "author:@me"
        }
        return "is:issue archived:false " + who
    }

    /// "/search/issues?q=…&sort=updated&order=desc&per_page=50", encoded.
    static func path(_ involvement: IssueInvolvement) -> String {
        var components = URLComponents()
        components.path = "/search/issues"
        components.queryItems = [URLQueryItem(name: "q", value: query(involvement)), URLQueryItem(name: "sort", value: "updated"),
                                 URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "per_page", value: String(perPage))]
        return components.url?.absoluteString ?? "/search/issues"
    }

    static func parseSearch(_ data: Data, involvement: IssueInvolvement, host: String = "github.com") -> [TrackedIssue]? {
        guard let root = jsonObject(data) as? [String: Any], let items = root["items"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            // The search lists pull requests too when the query allows it; they have a list of their own.
            guard item["pull_request"] == nil, let number = item["number"] as? Int, let url = item["html_url"] as? String else { return nil }
            let repositoryURL = item.text("repository_url")
            let repo = repositoryURL.components(separatedBy: "/repos/").last ?? ""
            return TrackedIssue(source: .github, host: host, container: repo, number: number, key: "#\(number)",
                                title: item.text("title"), body: item.text("body"),
                                state: item.text("state") == "closed" ? .closed : .open,
                                labels: item.list("labels").compactMap { $0["name"] as? String },
                                assignees: item.list("assignees").compactMap { $0["login"] as? String },
                                author: item.object("user").text("login"), url: url,
                                created: IssueDates.parse(item["created_at"]), updated: IssueDates.parse(item["updated_at"]),
                                involvement: [involvement])
        }
    }
}

// MARK: GitLab

/// GitLab's issues across projects: `scope=assigned_to_me` and `scope=created_by_me`; a mention is a to-do of yours
/// (`/todos?action=mentioned&type=Issue`), whose target is the issue.
enum GitLabIssues {
    static let perPage = 50

    static func path(_ involvement: IssueInvolvement) -> String {
        switch involvement {
        case .assigned: return "/issues?scope=assigned_to_me&state=all&order_by=updated_at&per_page=\(perPage)"
        case .created: return "/issues?scope=created_by_me&state=all&order_by=updated_at&per_page=\(perPage)"
        case .mentioned: return "/todos?type=Issue&action=mentioned&per_page=\(perPage)"
        }
    }

    static func parse(_ data: Data, involvement: IssueInvolvement, host: String) -> [TrackedIssue]? {
        guard let list = jsonObject(data) as? [[String: Any]] else { return nil }
        let issues = involvement == .mentioned ? list.map { $0.object("target") } : list
        return issues.compactMap { issue(from: $0, involvement: involvement, host: host) }
    }

    static func issue(from item: [String: Any], involvement: IssueInvolvement, host: String) -> TrackedIssue? {
        guard let number = item["iid"] as? Int, let url = item["web_url"] as? String else { return nil }
        // "group/sub/project#12" from the references; else the web address before "/-/issues/".
        let full = item.object("references").text("full")
        var container = full.components(separatedBy: "#").first ?? ""
        if container.isEmpty, let marker = url.range(of: "/-/issues/"), let start = URL(string: url)?.host.flatMap({ url.range(of: $0) }) {
            container = String(url[start.upperBound..<marker.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let assignees = item.list("assignees").compactMap { $0["username"] as? String }
        return TrackedIssue(source: .gitlab, host: host, container: container, number: number, key: "#\(number)",
                            title: item.text("title"), body: item.text("description"),
                            state: item.text("state") == "closed" ? .closed : .open,
                            labels: item["labels"] as? [String] ?? [], assignees: assignees,
                            author: item.object("author").text("username"), url: url,
                            created: IssueDates.parse(item["created_at"]), updated: IssueDates.parse(item["updated_at"]),
                            involvement: [involvement])
    }
}

// MARK: Gitea and Forgejo

/// Gitea's (and Forgejo's) search over every repository you can see: `assigned`, `mentioned` or `created`.
enum GiteaIssues {
    static let limit = 50

    static func path(_ involvement: IssueInvolvement) -> String {
        "/repos/issues/search?type=issues&state=all&limit=\(limit)&\(involvement.rawValue)=true"
    }

    static func parse(_ data: Data, involvement: IssueInvolvement, host: String) -> [TrackedIssue]? {
        guard let list = jsonObject(data) as? [[String: Any]] else { return nil }
        return list.compactMap { item in
            guard let number = item["number"] as? Int, let url = item["html_url"] as? String else { return nil }
            // A pull request is an issue to Gitea too; it carries `pull_request`.
            if let pull = item["pull_request"], !(pull is NSNull) { return nil }
            var assignees = item.list("assignees").compactMap { $0["login"] as? String }
            if assignees.isEmpty, let one = item.object("assignee")["login"] as? String { assignees = [one] }
            return TrackedIssue(source: .gitea, host: host, container: item.object("repository").text("full_name"), number: number,
                                key: "#\(number)", title: item.text("title"), body: item.text("body"),
                                state: item.text("state") == "closed" ? .closed : .open,
                                labels: item.list("labels").compactMap { $0["name"] as? String }, assignees: assignees,
                                author: item.object("user").text("login"), url: url,
                                created: IssueDates.parse(item["created_at"]), updated: IssueDates.parse(item["updated_at"]),
                                involvement: [involvement])
        }
    }
}

// MARK: Linear

/// Linear's GraphQL: the issues assigned to you and the ones you created, in one request. Linear has no search for
/// the issues that mention you.
enum LinearIssues {
    static let first = 50

    static var query: String {
        let fields = "identifier title description url createdAt updatedAt state { name type } team { key } "
            + "labels { nodes { name } } assignee { displayName name } creator { displayName name }"
        return "query NookIssues { viewer { "
            + "assignedIssues(first: \(first), orderBy: updatedAt) { nodes { \(fields) } } "
            + "createdIssues(first: \(first), orderBy: updatedAt) { nodes { \(fields) } } } }"
    }

    static var body: [String: Any] { ["query": query] }

    static func parse(_ data: Data) -> [TrackedIssue]? {
        guard let root = jsonObject(data) as? [String: Any] else { return nil }
        if let errors = root["errors"] as? [[String: Any]], !errors.isEmpty, root["data"] == nil || root["data"] is NSNull { return nil }
        let viewer = root.object("data").object("viewer")
        guard !viewer.isEmpty else { return nil }
        let assigned = viewer.object("assignedIssues").list("nodes").compactMap { issue(from: $0, involvement: .assigned) }
        let created = viewer.object("createdIssues").list("nodes").compactMap { issue(from: $0, involvement: .created) }
        return TrackedIssue.merged(assigned + created)
    }

    private static func person(_ item: [String: Any]) -> String {
        let display = item.text("displayName")
        return display.isEmpty ? item.text("name") : display
    }

    static func issue(from item: [String: Any], involvement: IssueInvolvement) -> TrackedIssue? {
        let key = item.text("identifier")
        guard !key.isEmpty, let url = item["url"] as? String else { return nil }
        let state = item.object("state")
        // Linear's state types: triage, backlog, unstarted, started, completed, canceled, duplicate.
        let closed = ["completed", "canceled", "duplicate"].contains(state.text("type"))
        let assignee = person(item.object("assignee"))
        return TrackedIssue(source: .linear, host: "linear.app",
                            container: item.object("team").text("key").isEmpty ? (key.components(separatedBy: "-").first ?? "") : item.object("team").text("key"),
                            number: nil, key: key, title: item.text("title"), body: item.text("description"),
                            state: closed ? .closed : .open, status: state.text("name"),
                            labels: item.object("labels").list("nodes").compactMap { $0["name"] as? String },
                            assignees: assignee.isEmpty ? [] : [assignee], author: person(item.object("creator")), url: url,
                            created: IssueDates.parse(item["createdAt"]), updated: IssueDates.parse(item["updatedAt"]),
                            involvement: [involvement])
    }
}

// MARK: Jira

/// Jira Cloud's search (`POST /rest/api/3/search/jql`): the issues assigned to you and the ones you reported. Jira has
/// no query for the issues that mention you.
enum JiraIssues {
    static let maxResults = 50
    static let path = "/rest/api/3/search/jql"
    static let fields = ["summary", "description", "status", "labels", "assignee", "reporter", "created", "updated", "project"]

    static func jql(_ involvement: IssueInvolvement) -> String? {
        switch involvement {
        case .assigned: return "assignee = currentUser() ORDER BY updated DESC"
        case .created: return "reporter = currentUser() ORDER BY updated DESC"
        case .mentioned: return nil
        }
    }

    static func body(_ jql: String) -> [String: Any] {
        ["jql": jql, "maxResults": maxResults, "fields": fields]
    }

    /// "acme.atlassian.net" from what was typed ("https://acme.atlassian.net/jira/…"); nil for anything else.
    static func normalizeSite(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        text = String(text.split(separator: "/").first ?? "")
        guard !text.isEmpty, !text.contains("@"), text.contains("."),
              text.allSatisfy({ $0.isLetter || $0.isNumber || "-.:".contains($0) }) else { return nil }
        return text
    }

    static func parse(_ data: Data, involvement: IssueInvolvement, site: String) -> [TrackedIssue]? {
        guard let root = jsonObject(data) as? [String: Any], let issues = root["issues"] as? [[String: Any]] else { return nil }
        return issues.compactMap { item in
            let key = item.text("key")
            guard !key.isEmpty else { return nil }
            let fields = item.object("fields")
            let status = fields.object("status")
            let assignee = fields.object("assignee").text("displayName")
            let project = fields.object("project").text("key")
            return TrackedIssue(source: .jira, host: site, container: project.isEmpty ? (key.components(separatedBy: "-").first ?? "") : project,
                                number: nil, key: key, title: fields.text("summary"), body: documentText(fields["description"]),
                                state: status.object("statusCategory").text("key") == "done" ? .closed : .open,
                                status: status.text("name"), labels: fields["labels"] as? [String] ?? [],
                                assignees: assignee.isEmpty ? [] : [assignee], author: fields.object("reporter").text("displayName"),
                                url: "https://\(site)/browse/\(key)",
                                created: IssueDates.parse(fields["created"]), updated: IssueDates.parse(fields["updated"]),
                                involvement: [involvement])
        }
    }

    /// The words of an Atlassian document (the v3 API's description): paragraphs, headings and list items each on a
    /// line of their own, a list item with "- " before it. A plain string (the v2 API) is taken as it is.
    static func documentText(_ value: Any?) -> String {
        if let text = value as? String { return text }
        guard let node = value as? [String: Any] else { return "" }
        var lines: [String] = []
        func inline(_ node: [String: Any]) -> String {
            switch node.text("type") {
            case "text": return node.text("text")
            case "hardBreak": return "\n"
            case "mention": return node.object("attrs").text("text")
            case "inlineCard": return node.object("attrs").text("url")
            case "emoji": return node.object("attrs").text("text")
            default: return node.list("content").map(inline).joined()
            }
        }
        func block(_ node: [String: Any], prefix: String) {
            switch node.text("type") {
            case "paragraph", "heading":
                let text = node.list("content").map(inline).joined()
                if !text.isEmpty { lines.append(prefix + text) }
            case "codeBlock":
                lines.append("```")
                lines.append(node.list("content").map(inline).joined())
                lines.append("```")
            case "bulletList", "orderedList":
                for item in node.list("content") { block(item, prefix: prefix) }
            case "listItem":
                var first = true
                for child in node.list("content") {
                    block(child, prefix: first ? prefix + "- " : prefix + "  ")
                    first = false
                }
            default:
                for child in node.list("content") { block(child, prefix: prefix) }
            }
        }
        block(node, prefix: "")
        return lines.joined(separator: "\n")
    }
}
