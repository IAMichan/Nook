import SwiftUI

/// A new session on a computer with Nook (a machine added with its code, `NookMachines`): as t3code starts a thread on
/// the host it is connected to, the session starts in Nook there over the live connection (`NookMachineLinks.start`)
/// and opens as that computer's row in the list. The folder is one that computer offers (`LaunchOptions`), found by the
/// name of the project chosen here or typed; nothing goes over SSH.
extension NewSessionComposer {
    /// The pairing id when the chosen machine is a computer with Nook.
    var nookComputer: String? { remoteMachine?.nookMachine }

    /// Fills the folder there with the one named as this Mac's `project` (or that computer's default), from what it
    /// offers. Left alone when you type a folder meanwhile or pick another place.
    func followOnNookComputer(_ project: String, pairing: String) {
        remoteFolderNeedsTyping = false
        let typed = remoteFolder
        remoteFolder = ""
        Task {
            let options = await NookMachineLinks.shared.launchOptions(pairing)
            guard remoteMachine?.nookMachine == pairing, config.projectPath == project, remoteFolder.isEmpty else { return }
            let choice = NookRemoteLaunch.Choice(agent: config.provider.rawValue, folder: typed, localProject: project, task: "")
            if let options, let found = NookRemoteLaunch.project(choice, in: options) {
                remoteFolder = found.path
            } else {
                remoteFolder = typed.isEmpty ? "~" : typed
                remoteFolderNeedsTyping = true
            }
        }
    }

    /// Starts the session there, then opens it (or, with `background`, leaves the box for the next one).
    func startOnNookComputer(_ pairing: String, machineName: String, background: Bool) {
        starting = true
        error = nil
        let request = checkedConfig
        let text = composerModel.outgoing(request.task).send
        let choice = NookRemoteLaunch.Choice(agent: request.provider.rawValue, model: request.model, plan: request.mode == .plan,
                                             worktree: request.isolation == .worktree, permission: request.permission.rawValue,
                                             effort: request.effort, folder: remoteFolder, localProject: config.projectPath,
                                             task: text)
        let key = draftKey
        Task {
            guard let options = await NookMachineLinks.shared.launchOptions(pairing) else {
                error = tr("nookRemote.start.unreachable", machineName)
                starting = false
                return
            }
            guard let launch = NookRemoteLaunch.request(choice, options: options) else {
                error = tr("nookRemote.start.nothing", machineName)
                starting = false
                return
            }
            let answer = await NookMachineLinks.shared.start(pairing, launch: launch)
            starting = false
            guard let answer, answer.ok, let created = answer.created else {
                error = answer?.message ?? tr("nookRemote.start.unreachable", machineName)
                return
            }
            ComposerDraftStore.shared.save(sessionID: key, text: "")
            NewSessionDraft.saved[key] = nil
            setTask("")
            images = []
            pendingID = UUID()
            if !background {
                started = true
                app.viewModel.continueSession(as: NookRemoteSessionID.make(machine: pairing, session: created), from: "new")
            }
        }
    }
}
