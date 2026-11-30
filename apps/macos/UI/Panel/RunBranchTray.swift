import SwiftUI

/// The session's branches in the tray, oldest first and the current one last, their names in one column so the pull
/// requests line up. A chat with many keeps the newest ones open and folds the older ones behind one row; unfolded, they
/// come a page at a time (`SessionBranches.pageSize`), so the tray never grows past the conversation. That row heads
/// the pull request section: `leading` (the other pull requests the session works on) comes right under it, so no pull
/// request sits above the fold.
struct RunBranchTray<Leading: View>: View {
    let rows: [SessionBranches.Row]
    let watches: [PullRequestWatch]
    /// The current branch's pull request can still change (a merged or closed one is only shown).
    let canWatchCurrent: Bool
    let runID: UUID
    let workspace: WorkspaceManager
    @ObservedObject var pullRequestSync: PullRequestSync
    @Binding var showsOlderBranches: Bool
    @ViewBuilder var leading: Leading
    /// Which page of earlier branches the open tray shows: 0 the newest.
    @State private var page = 0

    var body: some View {
        let aliases = PullRequestStatusStore.shared.repoAliases
        let folded = SessionBranches.folded(rows, open: showsOlderBranches, page: page)
        let titles = Dictionary(((pullRequestSync.earlier[runID] ?? []) + (pullRequestSync.links[runID] ?? []))
            .compactMap { link in link.title.map { (SessionBranches.place(link.url, aliases: aliases), $0) } },
            uniquingKeysWith: { _, newer in newer })
        if folded.hidden > 0 || showsOlderBranches && rows.count > SessionBranches.shownWhenFolded {
            HStack(spacing: NookTheme.Spacing.sm) {
                Button {
                    withAnimation(NookTheme.reveal) {
                        showsOlderBranches.toggle()
                        page = 0
                    }
                } label: {
                    HStack(spacing: NookTheme.Spacing.xs) {
                        DisclosureChevron(open: showsOlderBranches, size: 8.5, tint: nil, style: .upward)
                        Text(showsOlderBranches ? tr("ws.branches.hideOlder")
                                                : tr("ws.branches.showOlder", folded.hidden, folded.hiddenPullRequests))
                    }
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.nookPlain)
                Spacer(minLength: NookTheme.Spacing.sm)
                if showsOlderBranches, folded.pages > 1 { pager(folded) }
            }
            .padding(.leading, NookTheme.Spacing.xs)
            .padding(.vertical, NookTheme.Spacing.xxs)
        }
        leading
        ForEach(folded.shown) { row in
            branchRow(row,
                      watch: row.pullRequest.flatMap { SessionBranches.watch(for: $0.absoluteString, in: watches, aliases: aliases) },
                      title: row.pullRequest.flatMap { titles[SessionBranches.place($0.absoluteString, aliases: aliases)] },
                      canWatchCurrent: canWatchCurrent)
        }
    }

    /// The earlier branches show oldest first, so the newest page is the last: the left arrow goes back to older ones.
    private func pager(_ folded: SessionBranches.Fold) -> some View {
        TrayPager(start: folded.pageStart, end: folded.pageEnd, total: folded.earlier,
                  previous: folded.page < folded.pages - 1 ? { page = folded.page + 1 } : nil,
                  next: folded.page > 0 ? { page = folded.page - 1 } : nil)
    }

    /// One of the session's branches in the tray: its pull request with state, title and checks (watched from here, one
    /// at a time), or its name and "no pull request" while it has none. `canWatchCurrent`: the current branch's pull
    /// request can still change (a merged or closed one is only shown).
    @ViewBuilder
    private func branchRow(_ row: SessionBranches.Row, watch: PullRequestWatch?, title: String?, canWatchCurrent: Bool) -> some View {
        if let url = row.pullRequest {
            let watched = watch != nil
            PullRequestWatchStrip(url: url, watch: watch, branch: row.branch, isCurrent: row.isCurrent,
                                  title: title, toggle: watched || !row.isCurrent || canWatchCurrent ? {
                if watched { workspace.stopWatchingPullRequest(runID, url: url) } else { workspace.watchPullRequest(runID, url: url) }
            } : nil)
        } else if let branch = row.branch {
            BranchTrayRow(branch: branch, isCurrent: row.isCurrent)
        }
    }
}

/// "‹ 13–20 of 34 ›" at the right of a tray's header row: which rows of a long list show, with a step to the rows before
/// them in the list (left) and after them (right). A nil step is dimmed.
struct TrayPager: View {
    let start: Int
    let end: Int
    let total: Int
    let previous: (() -> Void)?
    let next: (() -> Void)?

    var body: some View {
        HStack(spacing: NookTheme.Spacing.xxs) {
            ToolbarIconButton("chevron.left", tr("ws.tray.previousPage"), height: 20, width: 20, enabled: previous != nil) { previous?() }
            Text(tr("ws.tray.pageRange", start, end, total))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
            ToolbarIconButton("chevron.right", tr("ws.tray.nextPage"), height: 20, width: 20, enabled: next != nil) { next?() }
        }
    }
}

/// The other pull requests a session works on, a page of `SessionBranches.pageSize` at a time once there are more, with
/// the pager on a quiet header row above them, so a session that touched dozens does not grow the tray past the
/// conversation.
struct PagedTrayRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    @ViewBuilder var row: (Item) -> Row
    @State private var page = 0

    var body: some View {
        let shown = SessionBranches.page(items, page: page)
        if shown.pages > 1 {
            HStack(spacing: NookTheme.Spacing.sm) {
                Text(tr("ws.tray.otherPullRequests", items.count))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: NookTheme.Spacing.sm)
                TrayPager(start: shown.start, end: shown.end, total: items.count,
                          previous: shown.page > 0 ? { page = shown.page - 1 } : nil,
                          next: shown.page < shown.pages - 1 ? { page = shown.page + 1 } : nil)
            }
            .padding(.leading, NookTheme.Spacing.xs)
            .padding(.vertical, NookTheme.Spacing.xxs)
        }
        ForEach(shown.items) { item in row(item) }
    }
}
