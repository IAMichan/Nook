import Foundation

/// The session's git step on the phone (`CompanionFeature.gitQuick`, `CompanionGit.swift`): the same step the Mac's
/// commit row offers (`GitQuickButton`, `HoverCardGitAction`), worked out by the same resolver, for a session Nook runs
/// (through its workspace) and one it only sees in a terminal (through its folder), so every coding agent gets it.
extension CompanionServer {
    /// What the session's branch needs now.
    func gitQuick(_ request: CompanionRequest, app: AppModel) async -> CompanionResponse {
        guard let session = request.session, let target = await gitTarget(session, app: app) else {
            return .failure(request.id, .unknownSession)
        }
        return CompanionResponse(id: request.id, ok: true, gitQuick: await gitDigest(target, session: session, app: app))
    }

    /// Starts the step the phone picked, when the branch still needs it: the answer comes at once with the step under
    /// way, and the outcome is kept for the next `git`.
    func gitAct(_ request: CompanionRequest, app: AppModel) async -> CompanionResponse {
        guard let session = request.session, let id = request.item else { return .failure(request.id, .badRequest) }
        guard let target = await gitTarget(session, app: app) else { return .failure(request.id, .unknownSession) }
        let digest = await gitDigest(target, session: session, app: app)
        guard digest.allows(id, confirmed: request.allow == true), let action = GitQuickAction(wire: id) else {
            // What changed since the phone looked (a step that runs, a branch that moved): it gets the state as it is
            // now, with "moved" (`CompanionGit.swift`).
            return CompanionResponse(id: request.id, ok: true, message: "moved", gitQuick: digest)
        }
        let workspace = app.workspace
        audit("git_" + id, digest.branch ?? "")
        gitOutcomes[session] = nil
        Task { @MainActor [weak self] in
            let outcome: GitQuickDigest.Outcome
            do {
                let link: URL?
                switch target {
                case .run(let runID): link = try await workspace.performQuickGit(runID, action, progress: { _ in })
                case .folder(let root): link = try await workspace.performQuickGit(folder: root, action, progress: { _ in })
                }
                ToastCenter.shared.gitQuick(action, result: .success(link), run: target.runID)
                outcome = .init(ok: true, text: tr(action.doneKey), link: link?.absoluteString, at: Date().timeIntervalSince1970)
            } catch {
                ToastCenter.shared.gitQuick(action, result: .failure(error))
                outcome = .init(ok: false, text: CompanionPolicy.clip(error.localizedDescription, limit: 400), link: nil,
                                at: Date().timeIntervalSince1970)
            }
            self?.gitOutcomes[session] = outcome
        }
        // The step is under way once the workspace tracks it; until then the phone shows the step's own name.
        var started = await gitDigest(target, session: session, app: app)
        if started.progress == nil { started.progress = tr(action.labelKey) }
        started.steps = []
        return CompanionResponse(id: request.id, ok: true, gitQuick: started)
    }

    /// Where a session's git lives: its workspace run, or the repository its terminal works in.
    enum GitTarget {
        case run(UUID)
        case folder(String)

        var runID: UUID? { if case .run(let id) = self { return id }; return nil }
    }

    private func gitTarget(_ session: String, app: AppModel) async -> GitTarget? {
        let workspace = app.workspace
        if let runID = UUID(uuidString: session), let run = workspace.run(runID) {
            // A session on another machine commits there, not from the phone through this Mac.
            guard !run.isRemote, run.repoRoot != nil else { return nil }
            // Not read since launch: the workspace reads it now, and the phone asks again.
            if workspace.git[runID]?.status == nil {
                workspace.refreshGit(runID, quiet: true)
                for _ in 0..<30 where workspace.git[runID]?.status == nil { try? await Task.sleep(for: .milliseconds(100)) }
            }
            return .run(runID)
        }
        guard CompanionAgents.handles(session) else { return nil }
        let key = String(session.dropFirst(CompanionAgents.terminalPrefix.count))
        guard let cwd = app.hub.sessions.first(where: { $0.id == key })?.cwd, !cwd.isEmpty else { return nil }
        let model = FolderGitModel(directory: cwd)
        await model.refresh()
        return model.root.map { .folder($0) }
    }

    /// The step the branch needs and the other way to go, in the Mac's words, with the step under way and how the last
    /// one ended.
    private func gitDigest(_ target: GitTarget, session: String, app: AppModel) async -> GitQuickDigest {
        let workspace = app.workspace
        var digest = GitQuickDigest()
        digest.outcome = gitOutcomes[session]
        let state: GitQuickState?
        switch target {
        case .run(let runID):
            digest.progress = workspace.quickGitProgress(runID)?.step
            digest.changed = workspace.git[runID]?.status?.files.count ?? 0
            // An agent at work is never committed under its hands.
            if workspace.run(runID)?.status.isActive == true {
                digest.note = tr("ws.error.busy")
                return digest
            }
            state = await workspace.quickGitState(runID)
        case .folder(let root):
            digest.progress = workspace.quickGitProgress(folder: root)?.step
            let model = FolderGitModel(directory: root)
            await model.refresh()
            guard let status = model.status else { return digest }
            digest.changed = status.files.count
            state = await workspace.quickGitState(folder: root, status: status)
        }
        guard let state else { return digest }
        digest.branch = state.branch
        digest.defaultBranch = state.isDefaultBranch
        guard digest.progress == nil else { return digest }
        switch GitQuickResolver.resolve(state) {
        case .success(let action):
            digest.steps = ([action] + GitQuickResolver.alternatives(state)).map(Self.step)
            digest.note = GitQuickResolver.destinationKey(state, action: action).map { tr($0) }
        case .failure(let reason):
            digest.note = tr(reason.key)
        }
        return digest
    }

    private static func step(_ action: GitQuickAction) -> GitQuickDigest.Step {
        GitQuickDigest.Step(id: action.wire, label: tr(action.labelKey), pushes: action.pushes, startsBranch: action.startsBranch)
    }
}
