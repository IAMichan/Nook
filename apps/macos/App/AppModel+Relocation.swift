import AppKit

// "Locate folder…" for a session whose folder moved, shared by the row menu, the session header and the command palette.

@MainActor
extension AppModel {
    /// Asks where the session's folder went and points every session in it (and its project's settings) at the new place.
    func locateFolder(forRun id: UUID) {
        guard let run = workspace.run(id) else { return }
        let old = SessionRelocation.missingRoot(run)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = tr("session.locateFolder.message", AgentPathFormat.tilde(old))
        panel.prompt = tr("session.locateFolder.prompt")
        // Start next to where it was: a renamed folder is usually beside its old name.
        panel.directoryURL = URL(fileURLWithPath: (old as NSString).deletingLastPathComponent, isDirectory: true)
        guard panel.runAboveNotch() == .OK, let url = panel.url else { return }
        let new = url.standardizedFileURL.path
        let moved = workspace.relinkProject(from: old, to: new)
        ToastCenter.shared.success(tr("session.locateFolder.done", (new as NSString).lastPathComponent),
                                   detail: moved > 1 ? tr("session.locateFolder.sessions", moved) : nil)
    }
}
