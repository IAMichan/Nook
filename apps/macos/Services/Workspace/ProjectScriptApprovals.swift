import Foundation

/// `nook.json` commands that wait for your yes before they run by themselves (`ProjectScriptTrust`).
struct ProjectScriptRequest: Identifiable, Equatable, Sendable {
    enum Purpose: String, Sendable {
        /// The setup scripts of a new (or brought back) worktree (`runOnWorktreeCreate`).
        case setup
        /// The cleanup of a settled session's worktree (`runOnSettle`).
        case settle
        /// A shell step of a workflow from the project's nook.json or from an agent (`AgentWorkflowRunner`).
        case workflow
    }

    let id: UUID
    /// The trust list's project key (`ProjectScriptTrust.projectKey`).
    let project: String
    /// Where the scripts would run.
    let folder: String
    /// Only the scripts that are not allowed yet; the allowed ones run without asking.
    let scripts: [ProjectScript]
    let purpose: Purpose
    /// The Nook session it belongs to, when there is one: its view shows the request above the composer.
    let runID: UUID?
    /// The Agents list's key of the session it belongs to ("run:<uuid>" or an agent session's id), for "View".
    let sessionKey: String?
}

enum ProjectScriptDecision: Sendable {
    /// Run these commands this once.
    case run
    /// Run them and remember these exact commands for the project.
    case always
    /// Go on without them.
    case skip
}

/// The requests that wait for you, and the wait itself. A request never holds anything but the scripts it asks for:
/// skipping it goes on without them, and stopping the session that waits (cancelling its task) skips too.
@MainActor
final class ProjectScriptApprovals: ObservableObject {
    static let shared = ProjectScriptApprovals(trust: .shared)

    @Published private(set) var pending: [ProjectScriptRequest] = []
    private var waiters: [UUID: CheckedContinuation<ProjectScriptDecision, Never>] = [:]
    let trust: ProjectScriptTrust
    /// Every answer, for the activity log (set by the app).
    var onDecision: ((ProjectScriptRequest, ProjectScriptDecision) -> Void)?

    init(trust: ProjectScriptTrust) {
        self.trust = trust
    }

    /// Which of `scripts` may run in `folder`: the allowed ones at once, the others after you said yes. Asks only when
    /// one is not allowed yet.
    func allowed(_ scripts: [ProjectScript], folder: String, project: String, purpose: ProjectScriptRequest.Purpose,
                 runID: UUID? = nil, sessionKey: String? = nil) async -> (run: [ProjectScript], skipped: [ProjectScript]) {
        let waiting = trust.untrusted(scripts, project: project)
        guard !waiting.isEmpty else { return (scripts, []) }
        let request = ProjectScriptRequest(id: UUID(), project: project, folder: folder, scripts: waiting, purpose: purpose,
                                           runID: runID, sessionKey: sessionKey)
        switch await ask(request) {
        case .run, .always:
            return (scripts, [])
        case .skip:
            let skipped = Set(waiting.map(\.id))
            return (scripts.filter { !skipped.contains($0.id) }, waiting)
        }
    }

    /// Shows `request` and waits for your answer; a cancelled task gets `.skip`.
    func ask(_ request: ProjectScriptRequest) async -> ProjectScriptDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ProjectScriptDecision, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .skip)
                    return
                }
                waiters[request.id] = continuation
                pending.append(request)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.decide(request.id, .skip) }
        }
    }

    /// Your answer. "Always allow" remembers the request's exact commands for its project, and lets every other request
    /// whose commands are now all allowed go on too.
    func decide(_ id: UUID, _ decision: ProjectScriptDecision) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        if decision == .always {
            trust.approve(request.scripts.map(\.command), project: request.project)
        }
        waiters.removeValue(forKey: id)?.resume(returning: decision)
        onDecision?(request, decision)
        guard decision == .always else { return }
        for other in pending where trust.untrusted(other.scripts, project: other.project).isEmpty {
            decide(other.id, .run)
        }
    }

    /// The requests of one Nook session.
    func requests(runID: UUID) -> [ProjectScriptRequest] {
        pending.filter { $0.runID == runID }
    }
}
