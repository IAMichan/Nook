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

/// The commands of a request as a short notice shows them (the panel's corner): every line when there are few, else the
/// first `limit` lines and a Show all that opens the rest. Foundation only, so the fold is tested on its own.
enum ProjectScriptPreview {
    static let limit = 4
    /// Over this many characters the lines wrap past `limit` rows in a toast's width, so the rest needs Show all too.
    static let longText = 240

    /// The commands, one per line (a command written over several lines keeps them).
    static func lines(_ scripts: [ProjectScript]) -> [String] {
        scripts.flatMap { $0.command.components(separatedBy: "\n") }
    }

    /// Whether the notice needs Show all: more lines than it shows, or text long enough to wrap past them.
    static func folds(_ scripts: [ProjectScript], limit: Int = limit) -> Bool {
        let all = lines(scripts)
        return all.count > limit || all.joined(separator: "\n").count > longText
    }

    /// What the notice shows: everything when expanded or short, else the first `limit` lines.
    static func text(_ scripts: [ProjectScript], expanded: Bool, limit: Int = limit) -> String {
        let all = lines(scripts)
        return (expanded ? all : Array(all.prefix(limit))).joined(separator: "\n")
    }
}

/// The requests that wait for you, and the wait itself. A request never holds anything but the scripts it asks for:
/// skipping it goes on without them, and stopping the session that waits (cancelling its task) skips too.
///
/// A cleanup request nobody answers does not wait forever: it is skipped when its session is archived or deleted
/// (`expire(runID:)`), and after `settleLifetime` (a day) in any case, as if you had pressed Skip.
@MainActor
final class ProjectScriptApprovals: ObservableObject {
    static let shared = ProjectScriptApprovals(trust: .shared)

    @Published private(set) var pending: [ProjectScriptRequest] = []
    private var waiters: [UUID: CheckedContinuation<ProjectScriptDecision, Never>] = [:]
    /// The timers that skip a cleanup request nobody answered, by request.
    private var expiries: [UUID: Task<Void, Never>] = [:]
    let trust: ProjectScriptTrust
    /// How long a cleanup request waits for an answer before it counts as skipped.
    let settleLifetime: Duration
    /// Every answer, for the activity log (set by the app).
    var onDecision: ((ProjectScriptRequest, ProjectScriptDecision) -> Void)?

    init(trust: ProjectScriptTrust, settleLifetime: Duration = .seconds(24 * 60 * 60)) {
        self.trust = trust
        self.settleLifetime = settleLifetime
    }

    /// Skips every request of a session that was archived or deleted: nobody is there to answer it any more.
    func expire(runID: UUID) {
        for request in pending where request.runID == runID { decide(request.id, .skip) }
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
                // A cleanup belongs to a session that is done: after a day it no longer waits. Setup holds a session
                // you start, which asks you in its own view, and ends with that session.
                if request.purpose == .settle {
                    let lifetime = settleLifetime
                    // The continuous clock counts while the Mac sleeps: a day is a day on the wall.
                    expiries[request.id] = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: lifetime, clock: .continuous)
                        guard !Task.isCancelled else { return }
                        self?.decide(request.id, .skip)
                    }
                }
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
        expiries.removeValue(forKey: id)?.cancel()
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
