import SwiftUI
import AppKit

/// One issue in full, beside the list: where it lives, its title and state, labels and assignees, and its description;
/// "Start session" opens the new-session composer on its project with the issue as the prompt, in a new worktree named
/// after it when "In a new worktree" is on. The sessions already working on it are listed, one click away.
struct IssueDetailView: View {
    let issue: TrackedIssue
    let close: () -> Void
    private var app: AppModel { AppModel.shared }
    @ObservedObject private var links = IssueSessionLinks.shared
    @AppStorage("issues.startInWorktree") private var worktree = true
    /// The folder on this Mac for the issue's repository (or the one last used for its tracker project); nil while
    /// looking, or when there is none.
    @State private var detected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.lg) {
            top
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.lg) {
                    facts
                    actions
                    sessions
                    description
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, NookTheme.Spacing.xl)
            }
        }
        .padding(.top, NookTheme.Spacing.xs)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: issue.id) {
            detected = nil
            detected = await app.projectFolder(for: issue)
        }
    }

    /// "GitHub · owner/name #12", and the buttons that open it on the web and close the panel.
    private var top: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            SiteIcon(domain: issue.source.domain, fallback: "smallcircle.filled.circle", tint: NookTheme.textTertiary, size: 14)
            Text(issue.source.name + " · " + issue.reference)
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: NookTheme.Spacing.sm)
            CopyIconButton(tr("issues.copyLink"), symbol: "link") { issue.url }
            ToolbarIconButton("arrow.up.right.square", tr("issues.openOnWeb")) {
                if let url = URL(string: issue.url) { NSWorkspace.shared.open(url) }
            }
            SidePanelCloseButton(help: tr("issues.close"), action: close)
        }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            Text(issue.title)
                .font(NookTheme.TextStyle.title)
                .foregroundStyle(NookTheme.paper)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: NookTheme.Spacing.sm) {
                IssueStateMark(open: issue.isOpen)
                Text(issue.status.isEmpty ? tr(issue.isOpen ? "issues.state.open" : "issues.state.closed") : issue.status)
                if !issue.author.isEmpty { Text(tr("issues.by", issue.author)) }
                if let updated = issue.updated { Text(tr("issues.updated", AgentFormat.short(Date().timeIntervalSince(updated)))) }
            }
            .font(NookTheme.TextStyle.detail)
            .foregroundStyle(NookTheme.textTertiary)
            if !issue.labels.isEmpty || !issue.assignees.isEmpty {
                HStack(spacing: NookTheme.Spacing.xs) {
                    ForEach(issue.labels, id: \.self) { NookTag($0) }
                    if !issue.assignees.isEmpty {
                        Label(issue.assignees.joined(separator: ", "), icon: "person")
                            .font(NookTheme.TextStyle.detail)
                            .foregroundStyle(NookTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            let reasons = IssueInvolvement.allCases.filter(issue.involvement.contains)
            if !reasons.isEmpty {
                Text(reasons.map { tr("issues.reason." + $0.rawValue) }.joined(separator: " · "))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
            }
        }
    }

    /// Favorites first, then recent projects, each once and only those that still exist.
    private var projects: [String] {
        let settings = app.workspace.settings
        var seen = Set<String>()
        return (settings.favoriteProjects + settings.recentProjects).filter { path in
            seen.insert(WorkspacePathPolicy.normalize(path)).inserted && FileManager.default.fileExists(atPath: path)
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            HStack(spacing: NookTheme.Spacing.xs) {
                if let detected {
                    NookPrimaryButton(title: tr("issues.start"), symbol: "play") { start(in: detected) }
                        .nookTip(tr("issues.startIn", (detected as NSString).lastPathComponent))
                }
                ComposerDropdown(width: 280, scrolls: true) {
                    PullRequestToolbarButton(symbol: "folder", title: detected == nil ? tr("issues.startInProject") : tr("issues.otherProject"))
                } content: {
                    DropdownHeader(title: tr("issues.startInProject"))
                    if projects.isEmpty { ListEmptyNote(tr("issues.noProjects"), padding: NookTheme.Spacing.md) }
                    ForEach(projects, id: \.self) { path in
                        DropdownRow(projectFolder: path, title: (path as NSString).lastPathComponent,
                                    detail: AgentPathFormat.tilde(path), chosen: path == detected) { start(in: path) }
                    }
                }
            }
            Toggle(tr("issues.inWorktree"), isOn: $worktree)
                .toggleStyle(.checkbox)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
                .nookTip(tr("issues.inWorktreeHint"))
        }
    }

    private func start(in project: String) {
        app.startSession(from: issue, in: project, worktree: worktree)
    }

    /// The sessions started from this issue, newest first.
    @ViewBuilder
    private var sessions: some View {
        let linked = links.links.values.filter { $0.issue.url == issue.url }.sorted { $0.created > $1.created }
        let runs = linked.compactMap { link in app.workspace.run(link.runID).map { (link, $0) } }
        if !runs.isEmpty {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                NookSectionLabel(tr("issues.sessions"), inset: NookTheme.Spacing.sm)
                ForEach(runs, id: \.0.runID) { _, run in
                    Button {
                        app.openWorkspace(run: run.id)
                    } label: {
                        HStack(spacing: NookTheme.Spacing.sm) {
                            Image(icon: "sparkles").foregroundStyle(NookTheme.iris)
                            Text(run.title).foregroundStyle(NookTheme.textStrong).lineLimit(1)
                            if let branch = run.branch {
                                Text(branch).font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            HoverGlyph("chevron.right", shown: true)
                        }
                        .font(NookTheme.TextStyle.body)
                        .padding(.horizontal, NookTheme.Spacing.sm)
                        .padding(.vertical, NookTheme.Spacing.xs)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.nookPlain)
                }
            }
        }
    }

    @ViewBuilder
    private var description: some View {
        let body = issue.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty {
            ListEmptyNote(tr("issues.noDescription"))
        } else {
            Text(body)
                .font(NookTheme.TextStyle.body)
                .foregroundStyle(NookTheme.textSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(NookTheme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panelCard()
        }
    }
}

/// The issue a session was started from, as a chip in its header: "#12" or "ENG-42" with the source's mark; a click
/// opens it on the Issues page, its menu opens it on the web or takes the link off.
struct LinkedIssueChip: View {
    let runID: UUID
    @ObservedObject private var links = IssueSessionLinks.shared
    @State private var hovering = false

    var body: some View {
        if let issue = links.issue(run: runID) {
            Menu {
                Button(tr("issues.chip.open")) { open(issue) }
                Button(tr("issues.openOnWeb")) { if let url = URL(string: issue.url) { NSWorkspace.shared.open(url) } }
                Divider()
                Button(tr("issues.chip.unlink"), role: .destructive) { links.unlink(run: runID) }
            } label: {
                HStack(spacing: NookTheme.Spacing.xxs) {
                    SiteIcon(domain: issue.source.domain, fallback: "smallcircle.filled.circle", tint: NookTheme.textTertiary, size: 11)
                    Text(issue.shortReference).monospacedDigit()
                }
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textSecondary)
                .padding(.horizontal, NookTheme.Spacing.sm)
                .padding(.vertical, NookTheme.Spacing.xxs)
                .roundedBackground(NookTheme.rowFill(selected: false, hovering: hovering), radius: NookTheme.Radius.chip)
            } primaryAction: {
                open(issue)
            }
            .nookMenuButton()
            .onHover { hovering = $0 }
            .nookTip(tr("issues.chip.help", issue.reference, issue.title))
            .accessibilityLabel(tr("issues.chip.help", issue.reference, issue.title))
        }
    }

    private func open(_ issue: IssueLink) {
        let id = IssueStore.shared.issues.first { $0.url == issue.url }?.id
        if let id {
            AppModel.shared.openIssues(issue: id)
        } else if let url = URL(string: issue.url) {
            NSWorkspace.shared.open(url)
        }
    }
}
