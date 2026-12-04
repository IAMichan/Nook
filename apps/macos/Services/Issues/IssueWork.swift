import Foundation

// Working on an issue: the prompt and branch of a session started from it, and the line its pull request carries so the
// forge or tracker links the two ("Closes #12", "Fixes ENG-42"). Foundation only, so it is tested on its own.

/// What a session keeps of the issue it was started from: enough for its chip and its pull request.
struct IssueLink: Codable, Equatable, Hashable, Sendable {
    var source: IssueSource
    var host: String
    var container: String
    var number: Int?
    var key: String
    var title: String
    var url: String

    init(_ issue: TrackedIssue) {
        source = issue.source
        host = issue.host
        container = issue.container
        number = issue.number
        key = issue.key
        title = issue.title
        url = issue.url
    }

    init(source: IssueSource, host: String, container: String, number: Int?, key: String, title: String, url: String) {
        self.source = source
        self.host = host
        self.container = container
        self.number = number
        self.key = key
        self.title = title
        self.url = url
    }

    /// "owner/name#12" or "ENG-42".
    var reference: String {
        guard source.isForge, let number else { return key }
        return container + "#\(number)"
    }

    /// "#12" or "ENG-42": short, for a chip.
    var shortReference: String {
        guard source.isForge, let number else { return key }
        return "#\(number)"
    }
}

/// The session a click on "Start session" prepares: its first prompt and the name of its worktree's branch.
enum IssueSessionStart {
    /// The most of the description that goes into the prompt; the link leads to the rest.
    static let maxBody = 6_000

    /// The issue as a task: what to do, where it is, and its description as the issue's author wrote it (marked as
    /// such, so the agent reads it as the issue's text rather than as your words).
    static func prompt(_ issue: TrackedIssue) -> String {
        var lines = ["Work on this issue: \(issue.title)", "\(issue.source.name) \(issue.reference): \(issue.url)"]
        let body = issue.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            let cut = body.count > maxBody ? String(body.prefix(maxBody)) + "\n…" : body
            lines += ["", "The issue's description:", "", cut]
        }
        lines += ["", "When you open a pull request for it, link it to \(issue.reference)."]
        return lines.joined(separator: "\n")
    }

    /// "123-fix-login-crash" or "eng-42-fix-login-crash": the issue's number or key, then the first meaningful words
    /// of its title.
    static func slug(_ issue: TrackedIssue) -> String {
        let id = issue.source.isForge ? issue.number.map(String.init) ?? "" : issue.key.lowercased()
        let words = WorktreeNaming.shortSlug(issue.title, maxWords: 4, limit: 32)
        let cleanID = WorktreeNaming.slug(id, limit: 24)
        if cleanID.isEmpty { return words }
        return words == "sessie" ? cleanID : cleanID + "-" + words
    }

    /// "nook/123-fix-login-crash-3fa2": named after the issue, unique thanks to a slice of the session's id, in the shape
    /// `WorktreeNaming.renamedBranch` still recognizes.
    static func branchName(_ issue: TrackedIssue, id: UUID, prefix: String = WorktreeNaming.branchPrefix) -> String {
        WorktreeNaming.normalizedBranchPrefix(prefix) + "/" + slug(issue) + "-" + String(id.uuidString.prefix(4)).lowercased()
    }
}

/// The line a pull request carries for the issue its session was started from.
enum IssueClosingReference {
    /// "Closes #12" in the issue's own repository, "Closes owner/name#12" in another one on the same host (both close it
    /// when the pull request merges), the address on another host (which only links it). "Fixes ENG-42" for Linear, whose
    /// integration closes on those words, and "Resolves PROJ-7" for Jira, which links the pull request by its key.
    /// `repository` is the pull request's: its host and path.
    static func line(for issue: IssueLink, host: String?, repository: String?) -> String {
        switch issue.source {
        case .linear: return "Fixes \(issue.key)"
        case .jira: return "Resolves \(issue.key)"
        case .github, .gitlab, .gitea:
            guard let number = issue.number else { return "Related to \(issue.url)" }
            let sameHost = host.map { $0.caseInsensitiveCompare(issue.host) == .orderedSame } ?? false
            guard sameHost else { return "Related to \(issue.url)" }
            let sameRepository = repository.map { $0.caseInsensitiveCompare(issue.container) == .orderedSame } ?? false
            return sameRepository ? "Closes #\(number)" : "Closes \(issue.container)#\(number)"
        }
    }

    /// The description with `line` in it, once: under a "## Related issues" heading when the description has one
    /// (in place of a lone "None"), otherwise at the end. A description that already names the issue stays as it is.
    static func apply(_ line: String, to body: String, issue: IssueLink) -> String {
        let lower = body.lowercased()
        let named = [issue.url.lowercased(), line.lowercased()]
            + (issue.source.isForge ? [] : [issue.key.lowercased()])
        if named.contains(where: { !$0.isEmpty && lower.contains($0) }) { return body }
        if issue.source.isForge, let number = issue.number,
           lower.range(of: #"(close[sd]?|fix(e[sd])?|resolve[sd]?)\s+([\w.\-/]*)#\#(number)\b"#, options: .regularExpression) != nil {
            return body
        }
        var lines = body.components(separatedBy: "\n")
        if let heading = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## related issues" }) {
            // The section runs to the next heading of the same or a higher level.
            let end = lines[(heading + 1)...].firstIndex { $0.hasPrefix("## ") || $0.hasPrefix("# ") } ?? lines.count
            let content = lines[(heading + 1)..<end].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if content.isEmpty || content.map({ $0.lowercased() }) == ["none"] || content.map({ $0.lowercased() }) == ["none."] {
                lines.replaceSubrange((heading + 1)..<end, with: ["", line, ""])
            } else {
                // After the section's last line with words, before the blank lines that lead to the next heading.
                var insert = end
                while insert > heading + 1, lines[insert - 1].trimmingCharacters(in: .whitespaces).isEmpty { insert -= 1 }
                lines.insert(line, at: insert)
            }
            var result = lines.joined(separator: "\n")
            while result.hasSuffix("\n\n") { result.removeLast() }
            return result
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? line : trimmed + "\n\n" + line
    }

    static func body(_ body: String, issue: IssueLink, host: String?, repository: String?) -> String {
        apply(line(for: issue, host: host, repository: repository), to: body, issue: issue)
    }
}
