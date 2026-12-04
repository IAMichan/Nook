import Foundation

/// Which session works on which issue. "Start session from issue" prepares a link for the project it opens the composer
/// on; the session that starts there with the issue's address still in its prompt takes it (`claim`). The session's
/// header shows the issue as a chip, and the pull request opened from its branch names the issue in its description
/// (`closingBody`). Kept on disk across launches.
@MainActor
final class IssueSessionLinks: ObservableObject {
    static let shared = IssueSessionLinks()

    struct Link: Codable, Equatable, Sendable {
        var issue: IssueLink
        var runID: UUID
        /// The session's branch, as it was last seen: the pull request is found by it.
        var branch: String
        var created = Date()
    }

    /// A start prepared from the Issues page, waiting for the composer's session.
    struct Pending: Equatable {
        var issue: IssueLink
        var project: String
        /// The worktree's branch named after the issue; nil when the session works in the folder itself.
        var branch: String?
        var at = Date()
    }

    @Published private(set) var links: [UUID: Link] = [:]
    private(set) var pending: [Pending] = []
    private let file: URL
    /// A start nobody followed up on goes after this long.
    private static let pendingLifetime: TimeInterval = 3600

    init(file: URL = NookPaths.supportDirectory.appendingPathComponent("issue-sessions.json")) {
        self.file = file
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Link].self, from: data) {
            links = Dictionary(saved.map { ($0.runID, $0) }, uniquingKeysWith: { _, newer in newer })
        }
        Self.publish(links)
    }

    func issue(run: UUID) -> IssueLink? { links[run]?.issue }

    /// "Start session from issue": the composer for `project` will open with the issue's prompt; the session that starts
    /// there takes this link.
    func prepare(_ issue: TrackedIssue, project: String, branch: String?) {
        let now = Date()
        pending.removeAll { $0.project == project || now.timeIntervalSince($0.at) > Self.pendingLifetime }
        pending.append(Pending(issue: IssueLink(issue), project: project, branch: branch, at: now))
    }

    /// The branch prepared for a session in `project` whose prompt still names the issue; nil otherwise (the composer
    /// then names the branch after the prompt, as always).
    func pendingBranch(project: String, task: String) -> String? {
        guard let match = pendingMatch(project: project, task: task) else { return nil }
        return match.branch
    }

    private func pendingMatch(project: String, task: String) -> Pending? {
        guard !pending.isEmpty, !project.isEmpty else { return nil }
        let now = Date()
        return pending.last { $0.project == project && now.timeIntervalSince($0.at) <= Self.pendingLifetime && task.contains($0.issue.url) }
    }

    /// A session started in `project`: when its prompt names a prepared issue, the session is linked to it.
    func claim(project: String, task: String, run: UUID, branch: String) {
        guard let match = pendingMatch(project: project, task: task) else { return }
        pending.removeAll { $0 == match }
        link(match.issue, run: run, branch: branch)
    }

    func link(_ issue: IssueLink, run: UUID, branch: String) {
        links[run] = Link(issue: issue, runID: run, branch: branch)
        save()
    }

    func unlink(run: UUID) {
        guard links.removeValue(forKey: run) != nil else { return }
        save()
    }

    /// The sessions' branches as they are now (an agent may rename its branch): the pull request is found by them.
    func follow(branches: [UUID: String]) {
        var changed = false
        for (run, branch) in branches where !branch.isEmpty {
            guard links[run] != nil, links[run]?.branch != branch else { continue }
            links[run]?.branch = branch
            changed = true
        }
        if changed { save() }
    }

    private func save() {
        Self.publish(links)
        guard let data = try? JSONEncoder().encode(links.values.sorted { $0.created < $1.created }) else { return }
        try? data.write(to: file, options: .atomic)
    }

    // MARK: For the pull request, from any thread

    private static let lock = NSLock()
    private nonisolated(unsafe) static var byBranch: [String: IssueLink] = [:]

    private static func publish(_ links: [UUID: Link]) {
        let map = Dictionary(links.values.filter { !$0.branch.isEmpty }.map { ($0.branch, $0.issue) }, uniquingKeysWith: { _, newer in newer })
        lock.lock(); defer { lock.unlock() }
        byBranch = map
    }

    nonisolated static func issue(branch: String) -> IssueLink? {
        lock.lock(); defer { lock.unlock() }
        return byBranch[branch]
    }

    /// The description of a pull request from `branch` on `repo`, naming the issue its session was started from; the
    /// description as it is when the branch has none.
    nonisolated static func closingBody(_ body: String, branch: String, repo: RemoteRepository) -> String {
        guard let issue = issue(branch: branch) else { return body }
        return IssueClosingReference.body(body, issue: issue, host: repo.hostName, repository: repo.path)
    }
}
