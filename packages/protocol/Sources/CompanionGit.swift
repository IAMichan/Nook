import Foundation

// The Mac's one git step for a session (`GitQuickButton`), on the phone (`CompanionFeature.gitQuick`): commit, push and
// a pull request in one go, as far as the session's branch needs, with the agent writing the commit message and the pull
// request on the Mac.
//
// `git` (`session`) reads what the branch needs: `gitQuick` in the answer. `gitAct` (`session`, `item`: a step's `id`
// from that answer) starts it; pushing to the default branch asks first, so the Mac refuses such a step unless `allow` is
// true; a step it no longer offers (another one runs, the branch moved) is answered with `message` "moved" and the state
// as it is now. The step runs on the Mac and can take a while (the agent writes): the answer comes at once with the step under
// way (`GitQuickDigest.progress`), and `git` tells how it ended (`GitQuickDigest.outcome`). A session that works is never
// committed under its agent's hands: the Mac lists no steps for it.

/// What a session's branch needs, as the Mac's commit row shows it.
struct GitQuickDigest: Codable, Equatable, Sendable {
    /// One step the Mac offers: `id` is what `gitAct` sends back, `label` the Mac's own words for its button.
    struct Step: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var label: String
        /// The step pushes: on the default branch it asks first (`GitQuickDigest.defaultBranch`).
        var pushes: Bool
        /// The step puts the changes on a new branch, which never lands on the default one.
        var startsBranch: Bool
    }

    /// How the last step ended: what it did (with the pull request it opened), or why it failed, in the Mac's words.
    struct Outcome: Codable, Equatable, Sendable {
        var ok: Bool
        var text: String
        /// The pull request the step opened, when it opened one.
        var link: String?
        /// When it ended (seconds since 1970), so the phone shows an outcome once.
        var at: Double
    }

    /// The steps on offer, the one the branch needs first; empty when there is nothing to do (`note` says why).
    var steps: [Step] = []
    var branch: String?
    /// The branch is the repository's default one: a step that pushes there asks first.
    var defaultBranch = false
    /// Where the work goes ("Adds to the open pull request of this branch."), or why there is nothing to do.
    var note: String?
    /// The step under way, in the Mac's words ("Writing the commit message…"); nil when none runs.
    var progress: String?
    var outcome: Outcome?
    /// How many files changed.
    var changed = 0

    /// The step `gitAct` may take now: one on offer, never while another runs, and never a push to the default branch
    /// without the confirmation.
    func allows(_ id: String, confirmed: Bool) -> Bool {
        guard progress == nil, let step = steps.first(where: { $0.id == id }) else { return false }
        return confirmed || !needsConfirmation(step)
    }

    /// Pushing straight to the default branch asks first, as on the Mac.
    func needsConfirmation(_ step: Step) -> Bool { defaultBranch && step.pushes && !step.startsBranch }
}
