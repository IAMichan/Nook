import AppKit

// "Continue on…": the confirmation before a session moves to another place, shared by the row menu and the command
// palette. The move itself is `WorkspaceManager.continueOn`; it pushes a temporary branch or copies the folder, so it is
// asked first and written to the audit log.

@MainActor
extension AppModel {
    /// Asks whether the session should go on at `place`, then moves it there and opens the new session.
    func confirmContinueOn(_ id: UUID, place: HandoffPlace) {
        guard let run = workspace.run(id) else { return }
        guard workspace.canContinueElsewhere(id) else {
            ToastCenter.shared.info(tr("session.continueOn.busy"))
            return
        }
        let name = workspace.placeName(place)
        let alert = NSAlert()
        alert.messageText = tr("session.continueOn.confirm", run.title, name)
        alert.informativeText = tr("session.continueOn.detail", run.provider.displayName) + "\n\n"
            + tr(workspace.continuesConversation(id) ? "session.continueOn.detail.resume" : "session.continueOn.detail.summary",
                 run.provider.displayName)
        alert.addButton(withTitle: tr("session.continueOn.button"))
        alert.addButton(withTitle: tr("button.cancel"))
        guard alert.runAboveNotch() == .alertFirstButtonReturn else { return }
        let args = "\(run.title) (\(run.provider.displayName)) → \(name)"
        Task {
            if let moved = await workspace.continueOn(id, to: place) {
                store.audit(tool: "session_continue_on", args: args, result: moved.uuidString)
                ToastCenter.shared.success(tr("ws.continueOn.done", name))
            } else {
                store.audit(tool: "session_continue_on", args: args, result: "error")
                ToastCenter.shared.error(tr("ws.continueOn.failedToast", name))
            }
        }
    }
}
