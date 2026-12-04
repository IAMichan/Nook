import Foundation
import Combine

/// Issues in the app: the background read with the notice for an issue newly assigned to you, the Issues page as a place
/// to go, and "Start session from issue".
extension AppModel {
    /// At launch: the quiet read in the background (only with a source set up), the notice, and the sessions' branches
    /// for the pull request that names their issue.
    func setUpIssues() {
        let store = IssueStore.shared
        store.onNewlyAssigned = { [weak self] issues in self?.noticeAssigned(issues) }
        store.followInBackground()
        Task { await store.refresh(quiet: true) }
        // Only the branches of the sessions linked to an issue, and only when one changed.
        workspace.$runs
            .map { runs -> [UUID: String] in
                let linked = IssueSessionLinks.shared.links
                guard !linked.isEmpty else { return [:] }
                return Dictionary(runs.compactMap { run in
                    guard linked[run.id] != nil, let branch = run.branch, !branch.isEmpty else { return nil }
                    return (run.id, branch)
                }, uniquingKeysWith: { first, _ in first })
            }
            .removeDuplicates()
            .sink { IssueSessionLinks.shared.follow(branches: $0) }
            .store(in: &bag)
    }

    /// Opens the Issues page, on one issue when given.
    func openIssues(issue id: String? = nil) {
        if let id { IssueStore.shared.requestedIssueID = id }
        viewModel.selectedAgentID = AgentsPage.issues
        viewModel.show(.panel(.agents))
    }

    /// One notice for the issues newly assigned to you: the issue itself when it is one, how many when there are more.
    private func noticeAssigned(_ issues: [TrackedIssue]) {
        guard !demoMode, let first = issues.first else { return }
        let title = issues.count == 1 ? tr("issues.notice.assigned") : tr("issues.notice.assignedMany", issues.count)
        let body = issues.count == 1 ? first.reference + " · " + first.title : issues.prefix(3).map(\.title).joined(separator: " · ")
        let open: () -> Void = { [weak self] in self?.openIssues(issue: issues.count == 1 ? first.id : nil) }
        logNotice(.waiting, title: title, detail: body, target: .agents, key: "issues.assigned." + first.id, source: .nook, app: "issues")
        deliverNotice(.nook, app: "issues", id: "issues.assigned." + first.id, pace: "issues.assigned", title: title, body: body,
                      card: { [weak self] in self?.viewModel.notify(title + " · " + body, button: tr("button.view"), action: open) },
                      strip: { [weak self] in self?.viewModel.notify(title + " · " + body, button: tr("button.view"), action: open) },
                      open: open)
    }

    // MARK: Start session from issue

    private static let issueProjectsKey = "issues.projects"

    /// The project an issue is worked on in: for a forge the folder on this Mac whose remote is its repository, for a
    /// tracker the folder last used for its team or project.
    func projectFolder(for issue: TrackedIssue) async -> String? {
        if issue.source.isForge, let folder = await projectFolder(repository: issue.container) { return folder }
        let remembered = (UserDefaults.standard.dictionary(forKey: Self.issueProjectsKey) as? [String: String])?[Self.projectKey(issue)]
        return remembered.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
    }

    private static func projectKey(_ issue: TrackedIssue) -> String {
        issue.source.rawValue + "|" + issue.host.lowercased() + "|" + issue.container.lowercased()
    }

    /// The new-session composer on `project`, its prompt filled in from the issue (nothing is sent: you read it and press
    /// send), in a new worktree named after the issue when `worktree` is on. The session that starts takes the issue
    /// along (`IssueSessionLinks`).
    func startSession(from issue: TrackedIssue, in project: String, worktree: Bool) {
        var projects = UserDefaults.standard.dictionary(forKey: Self.issueProjectsKey) as? [String: String] ?? [:]
        projects[Self.projectKey(issue)] = project
        UserDefaults.standard.set(projects, forKey: Self.issueProjectsKey)
        let branch = worktree ? IssueSessionStart.branchName(issue, id: UUID()) : nil
        IssueSessionLinks.shared.prepare(issue, project: project, branch: branch)
        PromptLinkInbox.shared.requestProject(project, isolation: worktree ? .worktree : .folder, text: IssueSessionStart.prompt(issue))
        openWorkspace(newSession: true)
    }
}
