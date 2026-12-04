import Foundation

/// Issues on the iPhone companion (docs/COMPANION.md, "Issues"): the list of Agents › Issues, read with the Mac's own
/// tokens. Read-only on the phone.
extension CompanionServer {
    /// The Mac's issue list as it is now; a stale one is read again in the background.
    func issues(_ request: CompanionRequest) -> CompanionResponse {
        Task { await IssueStore.shared.refresh() }
        let linked = Set(IssueSessionLinks.shared.links.values.map { $0.issue.url.lowercased() })
        let rows = IssueStore.shared.issues.map { Self.digest($0, linked: linked.contains($0.url.lowercased())) }
        return CompanionResponse(id: request.id, ok: true, issues: IssueDigest.trimmed(rows))
    }

    static func digest(_ issue: TrackedIssue, linked: Bool) -> IssueDigest {
        IssueDigest(url: issue.url, source: issue.source.rawValue, reference: issue.reference, container: issue.container,
                    title: CompanionPolicy.excerpt(issue.title), state: issue.state.rawValue,
                    status: issue.status.isEmpty ? nil : issue.status,
                    labels: issue.labels.isEmpty ? nil : Array(issue.labels.prefix(12)),
                    assignees: issue.assignees.isEmpty ? nil : Array(issue.assignees.prefix(6)),
                    involvement: IssueInvolvement.allCases.filter(issue.involvement.contains).map(\.rawValue),
                    updated: issue.updated?.timeIntervalSince1970, linked: linked ? true : nil)
    }
}
