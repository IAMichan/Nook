import Foundation

// Accounts whose login ran out: Nook does not send a session there on its own, and goes on once you signed in again.
// For every agent: a failed turn that says so (`AgentSignInFailure`) marks the account; where the agent can say it
// beforehand (`AccountSignInCheck`), it is asked right before a switch goes on there.

extension WorkspaceManager {
    /// A switch after a usage limit goes on at the new account: only when its login works. Otherwise the session waits
    /// with "Sign in again", and goes on once you did (`continueAfterSignIn`).
    func resumeAfterSwitch(_ id: UUID, provider: RunProvider, profileID: String, note: String) {
        let known = accountsNeedingSignIn.contains(profileID)
        let check = signInCheck
        Task { [weak self] in
            // What the agent says now wins over what an earlier turn said: you may have signed in elsewhere.
            let asked = await check?(provider, profileID)
            guard let self, let run = self.run(id), run.provider == provider, run.profileID == profileID,
                  !run.status.isActive, !run.archived else { return }
            if asked ?? known {
                self.holdForSignIn(id, provider: provider, profileID: profileID)
                return
            }
            if asked == false { self.noteSignedIn(profileID) }
            self.append(id, RunEvent(kind: .system, text: note, tool: "resume"))
            self.send(id, text: UsageLimits.resumeMessage)
        }
    }

    /// The session waits for you to sign in again, without a turn that can only fail.
    private func holdForSignIn(_ id: UUID, provider: RunProvider, profileID: String) {
        accountsNeedingSignIn.insert(profileID)
        heldForSignIn.insert(id)
        update(id) {
            if $0.status != .failed { _ = $0.move(to: .failed) }
            $0.statusDetail = tr("agents.notice.signIn")
        }
        append(id, RunEvent(kind: .system, text: tr("ws.signIn.held", provider.displayName), tool: "resume"))
    }

    /// Whether this failed session waits for you to sign in again: its turn said so, or a switch held it.
    func needsSignIn(_ run: WorkspaceRun) -> Bool {
        guard run.status == .failed, AgentSignInFailure.canSignInAgain(run.provider) else { return false }
        return AgentSignInFailure.needsSignIn(run.statusDetail) || heldForSignIn.contains(run.id)
            || accountsNeedingSignIn.contains(run.profileID)
    }

    /// Signed in again: a session a switch held goes on where it left off; any other runs its failed turn again.
    func continueAfterSignIn(_ id: UUID) {
        guard heldForSignIn.remove(id) != nil else { return retry(id) }
        guard let run = run(id), run.canContinue else { return }
        append(id, RunEvent(kind: .system, text: tr("ws.limit.resumingSwitchedAgent", run.provider.displayName), tool: "resume"))
        send(id, text: UsageLimits.resumeMessage)
    }

    /// This account's login works again (a turn ended normally on it, or you signed in).
    func noteSignedIn(_ profileID: String) {
        if accountsNeedingSignIn.contains(profileID) { accountsNeedingSignIn.remove(profileID) }
    }
}
