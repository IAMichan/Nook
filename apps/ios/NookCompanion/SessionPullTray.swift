import SwiftUI

/// The pull request section of the tray above a session's composer, as the Mac's (`RunBranchTray`, `PullRequestWatchStrip`):
/// every pull request the session works on, its own branch's at the bottom right above the box, each with its state,
/// title, number and checks. A session that touched many keeps the nearest `shownWhenFolded` in sight and folds the rest
/// behind one row, so the tray never grows past the conversation. A tap opens the pull request's page on the phone.
struct SessionPullTray: View {
    /// In the order they show, top to bottom (`ordered`).
    let pulls: [PullDigest]
    /// The session's branch, whose pull request is the current one.
    let branch: String?
    @State private var showsOlder = false
    @Environment(\.openPullRequest) private var openPullRequest
    @Environment(\.openURL) private var openURL

    /// As many as the Mac's tray keeps open while folded (`SessionBranches.shownWhenFolded`).
    static let shownWhenFolded = 3

    /// The session's pull requests as the tray lists them: the others first, the open ones nearest the box (the Mac lists
    /// them open first, newest on top), then the one of its own branch, where a new one appears too.
    static func ordered(_ pulls: [PullDigest], branch: String?) -> [PullDigest] {
        let isCurrent = { (pull: PullDigest) in branch.map { !$0.isEmpty && pull.headBranch == $0 } ?? false }
        return pulls.filter { !isCurrent($0) }.reversed() + pulls.filter(isCurrent)
    }

    var body: some View {
        let hidden = showsOlder ? 0 : max(0, pulls.count - Self.shownWhenFolded)
        VStack(alignment: .leading, spacing: 0) {
            if pulls.count > Self.shownWhenFolded {
                Button {
                    withAnimation(Theme.reveal) { showsOlder.toggle() }
                } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        Image(icon: showsOlder ? "chevron.down" : "chevron.up").font(Theme.font(9, .bold))
                        Text(showsOlder ? String(localized: "Hide earlier pull requests")
                                        : String(localized: "\(hidden) more pull requests"))
                        Spacer(minLength: 0)
                    }
                    .font(Theme.TextStyle.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressFade())
            }
            ForEach(pulls.dropFirst(hidden)) { pull in row(pull) }
        }
    }

    private func row(_ pull: PullDigest) -> some View {
        let current = branch.map { !$0.isEmpty && pull.headBranch == $0 } ?? false
        return Button { open(pull) } label: {
            HStack(spacing: Theme.Spacing.sm) {
                PullStateMark(state: pull.state, conflict: pull.conflict)
                Text(verbatim: pull.title.isEmpty ? "#\(pull.number)" : pull.title)
                    .font(Theme.TextStyle.detail)
                    .foregroundStyle(current ? Theme.paper : Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Theme.Spacing.sm)
                Text(verbatim: "#\(pull.number)")
                    .font(Theme.TextStyle.caption)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize()
                ChecksMark(ci: pull.ci).font(Theme.TextStyle.caption)
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFade())
        .opacity(current ? 1 : 0.72)
        .accessibilityLabel(Text(verbatim: "\(pull.title) #\(pull.number)"))
        .accessibilityHint("Opens the pull request")
    }

    /// The pull request's page on the phone, else its page on the web.
    private func open(_ pull: PullDigest) {
        Haptics.tap()
        if let openPullRequest {
            openPullRequest(PullRoute(url: pull.url))
        } else if let url = URL(string: pull.url) {
            openURL(url)
        }
    }
}
