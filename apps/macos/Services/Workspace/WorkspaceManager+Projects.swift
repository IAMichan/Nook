import Foundation

/// Attaching and removing additional project folders on a session, before or during a conversation.
/// Every agent receives the change via `<nook_context>` and `workspace_info`, and agents with native sandbox or
/// directory flags (`ProviderCapabilities.additionalDirectories`) update their own workspace access accordingly.
extension WorkspaceManager {
    static func projectLabel(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// Attaches an additional local project folder to session `id`. Works while idle or mid-turn.
    @discardableResult
    func addExtraProject(_ id: UUID, path: String) -> Bool {
        guard let run = run(id), !run.isRemote else { return false }
        guard let updated = SessionProjects.adding(
            project: path,
            own: run.workingDirectory,
            primary: run.projectPath,
            to: run.attachedProjects
        ), let added = updated.last else { return false }
        update(id) { $0.extraProjects = updated }
        settings.rememberProject(added)
        append(id, RunEvent(kind: .system, text: tr("ws.projects.added", Self.projectLabel(for: added)),
                            tool: "projects", detail: added))
        applyExtraProjectsChange(id)
        scheduleSave()
        return true
    }

    /// Detaches an additional local project folder from session `id`. Works while idle or mid-turn.
    @discardableResult
    func removeExtraProject(_ id: UUID, path: String) -> Bool {
        guard let run = run(id), !run.isRemote else { return false }
        guard let updated = SessionProjects.removing(project: path, from: run.attachedProjects) else { return false }
        let clean = SessionProjects.normalized(path)
        update(id) { run in
            run.extraProjects = updated.isEmpty ? nil : updated
            if let others = run.otherProjects,
               let kept = SessionProjects.removing(project: clean, from: others) {
                run.otherProjects = kept.isEmpty ? nil : kept
            }
        }
        append(id, RunEvent(kind: .system, text: tr("ws.projects.removed", Self.projectLabel(for: clean)),
                            tool: "projects", detail: clean))
        applyExtraProjectsChange(id)
        scheduleSave()
        return true
    }

    /// Toggles an additional local project folder on session `id`.
    func toggleExtraProject(_ id: UUID, path: String) {
        guard let run = run(id), !run.isRemote else { return }
        if run.attachedProjects.contains(where: { SessionProjects.isSameProject($0, as: path) }) {
            removeExtraProject(id, path: path)
        } else {
            addExtraProject(id, path: path)
        }
    }

    /// Applies an extra-projects change to the session's live or parked agent connection according to its capability.
    private func applyExtraProjectsChange(_ id: UUID) {
        guard let run = run(id) else { return }
        switch run.provider.capabilities.additionalDirectories {
        case .launchFlag:
            // Launch-flag agents (Claude Code) take `--add-dir` at process launch: recycle a parked process right away,
            // or mark an active turn so the process is not reused afterwards.
            if processes[id] != nil {
                claudeChangedDuringTurn.insert(id)
            } else {
                closeClaudeProcess(id)
            }
        case .launchListFlag:
            // ACP agents with launch-time directory flags (Gemini CLI): reconnect idle client now, or after the turn.
            if turns[id] != nil {
                acpRestartAfterTurn.insert(id)
            } else {
                closeAcpClient(id)
            }
        case .codexWritableRoots:
            // Codex app-server passes `writableRoots` on every `turn/start` (and `codex exec` takes `--add-dir` per turn).
            break
        case .openCodeRules:
            // OpenCode's server updates `external_directory` permission rules live without restarting the session.
            if openCodeLinks[id]?.sessionID != nil {
                Task { await applyOpenCodeSettings(id) }
            }
        case .contextOnly:
            // Delivered on the next turn/steer through `<nook_context>` and `workspace_info`.
            break
        }
    }

    /// Attaches a `<nook_context>` note when `extraProjects` changed since the agent was last informed, updating
    /// `extraProjectsTold` so the note is only sent once per change.
    func withExtraProjectsNote(_ id: UUID, _ text: String) -> String {
        guard let run = run(id), !run.isRemote else { return text }
        let current = run.attachedProjects
        guard let note = SessionProjects.pendingNote(
            current: current,
            told: run.extraProjectsTold,
            primary: run.workingDirectory,
            name: Self.projectLabel(for:)
        ) else { return text }
        update(id) { $0.extraProjectsTold = current.isEmpty ? nil : current }
        return SessionProjects.attachNote(note, to: text)
    }
}
