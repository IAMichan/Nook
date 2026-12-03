import SwiftUI

/// The Mac's commit row for a session (`GitQuickButton`), on the phone (`CompanionFeature.gitQuick`): the one step the
/// branch needs (commit, push, a pull request, or pull), with the other way to go beside it and a line on where the work
/// goes. The agent writes the commit message and the pull request on the Mac. Pushing to the default branch asks first.
/// While the step runs it shows which part; when it ends it says how, with the pull request it opened a tap away.
/// Nothing shows while there is nothing to say, so a clean branch adds nothing to the screen.
struct GitStepCard: View {
    @Environment(CompanionClient.self) private var client
    let sessionID: String
    /// Read again when this changes (the session's last update), so the card follows the agent's work.
    var refresh: Double = 0
    @State private var digest: GitQuickDigest?
    @State private var confirming: GitQuickDigest.Step?
    @Environment(\.openPullRequest) private var openPullRequestPage
    /// How the last step ended, for an hour after it did: later the branch's state says enough.
    private var outcome: GitQuickDigest.Outcome? {
        guard let outcome = digest?.outcome, Date().timeIntervalSince1970 - outcome.at < 3600 else { return nil }
        return outcome
    }

    var body: some View {
        // A stack, not a group: an empty group has no view to run `task` on, so the card would never load.
        VStack(spacing: 0) {
            if let digest, digest.progress != nil || !digest.steps.isEmpty || outcome != nil {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    header(digest)
                    if let progress = digest.progress {
                        HStack(spacing: Theme.Spacing.md) {
                            ProgressView().controlSize(.small)
                            Text(progress).font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary)
                        }
                    } else if let outcome {
                        outcomeLine(outcome)
                    }
                    if digest.progress == nil, !digest.steps.isEmpty {
                        if let note = digest.note {
                            Text(note).font(Theme.TextStyle.detail).foregroundStyle(Theme.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        buttons(digest)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .card(padding: Theme.Spacing.lg)
                .transition(.opacity)
            }
        }
        .animation(Theme.reveal, value: digest)
        .task(id: refresh) { await load() }
        // While a step runs, look again every two seconds until it ends.
        .task(id: digest?.progress) {
            guard digest?.progress != nil else { return }
            while !Task.isCancelled, digest?.progress != nil {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await load()
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { step in
            Button("Push anyway", role: .destructive) { start(step, confirmed: true) }
        } message: { _ in
            Text("This is the default branch: the changes go straight to it on the remote.")
        }
    }

    private var confirmTitle: String {
        String(localized: "Push to \(digest?.branch ?? "")?")
    }

    private func header(_ digest: GitQuickDigest) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(icon: "arrow.triangle.branch").font(Theme.font(12, .semibold)).foregroundStyle(Theme.textTertiary)
            if let branch = digest.branch {
                Text(verbatim: branch).font(Theme.TextStyle.code).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.sm)
            if digest.changed > 0 {
                Text("\(digest.changed) files changed").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func buttons(_ digest: GitQuickDigest) -> some View {
        // Side by side where they fit; one under the other on a narrow iPhone or with large text, so no label is cut
        // (the buttons keep their own width).
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.sm) {
                stepButtons(digest)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                stepButtons(digest)
            }
        }
        .disabled(client.isOffline)
    }

    @ViewBuilder
    private func stepButtons(_ digest: GitQuickDigest) -> some View {
        if let first = digest.steps.first {
            NookPrimaryButton(title: first.label, symbol: Self.symbol(first.id)) { tap(first, in: digest) }
        }
        ForEach(digest.steps.dropFirst()) { step in
            NookGhostButton(title: step.label, symbol: Self.symbol(step.id)) { tap(step, in: digest) }
        }
    }

    private func outcomeLine(_ outcome: GitQuickDigest.Outcome) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
            Image(icon: outcome.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(outcome.ok ? Theme.mint : Theme.coral)
            Text(outcome.text).font(Theme.TextStyle.detail).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let link = outcome.link {
                Button {
                    Haptics.tap()
                    openPullRequest(link)
                } label: {
                    // A finger's height to tap, however short the line beside it.
                    Text("View PR")
                        .font(Theme.TextStyle.label)
                        .foregroundStyle(Theme.paper)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFade())
            }
        }
    }

    @Environment(\.openURL) private var openURL

    /// In the app's own pull request page, pushed on the screen's stack (`pullRequestDestination`), when the Mac shows
    /// pull requests to this phone; else in the browser.
    private func openPullRequest(_ link: String) {
        if client.can(CompanionFeature.pullRequests), client.allows(.read), let openPullRequestPage {
            openPullRequestPage(PullRoute(url: link))
        } else if let url = URL(string: link) {
            openURL(url)
        }
    }

    private func tap(_ step: GitQuickDigest.Step, in digest: GitQuickDigest) {
        Haptics.tap()
        if digest.needsConfirmation(step) { confirming = step } else { start(step, confirmed: false) }
    }

    private func start(_ step: GitQuickDigest.Step, confirmed: Bool) {
        confirming = nil
        Task {
            if let next = await client.gitAct(sessionID, step: step.id, confirmed: confirmed) { digest = next }
        }
    }

    private func load() async {
        guard let next = await client.gitQuick(sessionID), next != digest else { return }
        digest = next
    }

    private static func symbol(_ id: String) -> String {
        switch id {
        case "commit": return "checkmark.circle"
        case "commitPush", "push": return "arrow.up.circle"
        case "pull": return "arrow.down.circle"
        case "branchCommitPushPR", "branchPushPR": return "arrow.triangle.branch"
        default: return PullRequestMark.generic
        }
    }
}

extension EnvironmentValues {
    /// Pushes a pull request's page on the screen's stack; set by `pullRequestDestination()`, nil elsewhere.
    @Entry var openPullRequest: ((PullRoute) -> Void)? = nil
}

extension View {
    /// Lets what is inside (a `GitStepCard`'s "View PR") push a pull request's page on this screen's stack. Put it on
    /// the screen itself, outside any lazy stack, where a navigation destination is not seen.
    func pullRequestDestination() -> some View { modifier(PullRequestDestination()) }
}

private struct PullRequestDestination: ViewModifier {
    @State private var opened: PullRoute?

    func body(content: Content) -> some View {
        content
            .environment(\.openPullRequest) { opened = $0 }
            .navigationDestination(item: $opened) { route in PullRequestDetailView(url: route.url) }
    }
}
