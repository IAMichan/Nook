import SwiftUI
import AppKit

/// The issues that need you, beside the pull requests: the ones assigned to you, mentioning you or written by you, from
/// every forge and tracker set up in Settings › Pull requests (GitHub, GitLab, Gitea and Forgejo, Linear, Jira). Chips
/// for your part in them, a search, Filters (state, source, repository, label, assignee) and saved views over a list
/// grouped by repository or project. A click opens the issue beside the list (in its place when the page is narrow),
/// where "Start session" opens the new-session composer on its project with the issue as the prompt.
struct IssuesPanel: View {
    private var app: AppModel { AppModel.shared }
    @ObservedObject private var store = IssueStore.shared
    @State private var openID: String?
    @FocusState private var searching: Bool
    @AppStorage("nook.issues.panelWidth") private var panelWidth: Double = 0
    private static let splitWidth: CGFloat = 860
    private static let minimumPanel: Double = 360
    private static let minimumList: Double = 360

    private var opened: TrackedIssue? { openID.flatMap(store.issue(id:)) }

    var body: some View {
        GeometryReader { geometry in
            let total = Double(geometry.size.width)
            let split = geometry.size.width >= Self.splitWidth
            let issue = opened
            let beside = issue != nil && split
            HStack(alignment: .top, spacing: 0) {
                if issue == nil || beside {
                    list(selected: beside ? openID : nil).frame(maxWidth: .infinity)
                }
                if let issue {
                    if beside {
                        IssueDetailView(issue: issue, close: { openID = nil })
                            .sidePanel(.trailing, width: panelWidthBinding(total), defaultWidth: (total / 2).rounded(),
                                       minimum: Self.minimumPanel, available: total,
                                       rest: max(Self.minimumList, total * 0.3) + PanelSplit.handle)
                    } else {
                        IssueDetailView(issue: issue, close: { openID = nil })
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .sidePanelsOpenAtOnce(beside)
        }
        .onReceive(store.$requestedIssueID.removeDuplicates()) { id in
            guard let id else { return }
            store.requestedIssueID = nil
            openID = id
        }
    }

    private func panelWidthBinding(_ total: Double) -> Binding<Double> {
        Binding(get: { panelWidth > 0 ? panelWidth : (total / 2).rounded() }, set: { panelWidth = $0 })
    }

    // MARK: List

    private func list(selected: String?) -> some View {
        let shown = store.filter.apply(store.issues)
        return VStack(alignment: .leading, spacing: NookTheme.Spacing.lg) {
            PanelListHeader(tr("issues.title"), count: store.issues.count(where: { $0.isOpen && $0.involvement.contains(.assigned) })) {
                if !store.showsProgress, let read = store.lastRead { PullRequestFreshness(date: read) }
                NookIconButton(systemName: "gearshape", label: tr("issues.settings"), size: 28) { app.openSettings(section: .pullRequests) }
                RefreshIconButton(label: tr("issues.refresh"), turning: store.showsProgress) {
                    Task { await store.refresh(force: true) }
                }
            }
            if !store.loaded {
                PatientSpinner()
            } else if !store.available && store.issues.isEmpty {
                WSEmptyState(symbol: "smallcircle.filled.circle", title: tr("issues.notConnected"), message: tr("issues.notConnectedDetail"),
                             action: (title: tr("issues.connect"), run: { app.openSettings(section: .pullRequests) }))
            } else {
                involvementChips
                toolbar
                ForEach(store.statuses.filter { $0.error != nil }, id: \.targetID) { status in
                    InlineErrorText(tr("issues.readFailed", status.name, status.error ?? ""))
                        .padding(.horizontal, NookTheme.Spacing.xs)
                }
                if shown.isEmpty {
                    if store.filter.isActive {
                        WSEmptyState(symbol: "line.3.horizontal.decrease.circle", title: tr("issues.noMatch"), message: tr("issues.noMatchDetail"),
                                     action: (title: tr("issues.clearFilter"), run: { store.filter = IssueFilter() }))
                    } else {
                        WSEmptyState(symbol: "checkmark.circle", title: tr("issues.none"), message: tr("issues.noneDetail"))
                    }
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                            if store.filter.isActive { matchCount(shown: shown.count) }
                            ForEach(IssueGroup.grouped(shown)) { group in
                                groupHeading(group)
                                ForEach(group.issues) { issue in
                                    if issue.id != group.issues.first?.id { NookRowSeparator() }
                                    IssueRow(issue: issue, selected: selected == issue.id, linked: IssueSessionLinks.shared.links.values.contains { $0.issue.url == issue.url }) {
                                        openID = issue.id
                                    }
                                    .equatable()
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, NookTheme.Spacing.lg)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The last list shows at once; a stale one is read again, every minute while the page is open, and as you come back.
        .task {
            while !Task.isCancelled {
                await store.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refresh() }
        }
    }

    /// All, Assigned, Mentioned, Created: your part in them, each with its count of open issues.
    private var involvementChips: some View {
        let open = store.issues.filter(\.isOpen)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: NookTheme.Spacing.xs) {
                NookFilterChip(title: tr("issues.involvement.all"), count: open.count, selected: store.filter.involvement == nil) {
                    store.filter.involvement = nil
                }
                ForEach(IssueInvolvement.allCases) { involvement in
                    NookFilterChip(title: tr("issues.involvement." + involvement.rawValue),
                                   count: open.count(where: { $0.involvement.contains(involvement) }),
                                   selected: store.filter.involvement == involvement) {
                        store.filter.involvement = store.filter.involvement == involvement ? nil : involvement
                    }
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            NookSearchField(prompt: tr("issues.search"), text: $store.filter.search, focus: $searching, onEscape: { searching = false })
            IssueViewsMenu(store: store)
            IssueFilterMenu(filter: $store.filter, facets: IssueFacets(store.issues))
        }
        .keyCommand("chat.find") { searching = true }
    }

    private func matchCount(shown: Int) -> some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            Text(tr("issues.shownOf", shown, store.issues.count)).monospacedDigit()
            Button(tr("issues.clearFilter")) { store.filter = IssueFilter() }
                .buttonStyle(.nookPlain)
                .foregroundStyle(NookTheme.textSecondary)
            Spacer(minLength: 0)
        }
        .font(NookTheme.TextStyle.detail)
        .foregroundStyle(NookTheme.textTertiary)
        .padding(.horizontal, NookTheme.Spacing.xs)
        .padding(.bottom, NookTheme.Spacing.sm)
    }

    private func groupHeading(_ group: IssueGroup) -> some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            SiteIcon(domain: group.source.domain, fallback: "folder", tint: NookTheme.textTertiary, size: 13)
            Text(group.container.isEmpty ? group.source.name : group.container)
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(group.issues.count)").font(NookTheme.TextStyle.caption).monospacedDigit().foregroundStyle(NookTheme.textMuted)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.top, NookTheme.Spacing.md)
        .padding(.bottom, NookTheme.Spacing.xs)
    }
}

/// The mark of an issue's state: an open circle while it is open, a check in the done color once it is closed.
struct IssueStateMark: View {
    let open: Bool
    var size: CGFloat = 13

    var body: some View {
        Image(icon: open ? "smallcircle.filled.circle" : "checkmark.circle")
            .font(NookTheme.font(size, .medium))
            .foregroundStyle(open ? NookTheme.textSecondary : NookTheme.mint)
            .accessibilityLabel(tr(open ? "issues.state.open" : "issues.state.closed"))
    }
}

/// One issue in the list: its state, title, and under it the reference, the source's own status, the labels and when
/// it last changed; a small mark when a session works on it.
struct IssueRow: View, Equatable {
    let issue: TrackedIssue
    let selected: Bool
    let linked: Bool
    let action: () -> Void
    @State private var hovering = false

    static func == (lhs: IssueRow, rhs: IssueRow) -> Bool {
        lhs.issue == rhs.issue && lhs.selected == rhs.selected && lhs.linked == rhs.linked
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: NookTheme.Spacing.md) {
                IssueStateMark(open: issue.isOpen)
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(issue.title.isEmpty ? issue.reference : issue.title)
                        .font(NookTheme.TextStyle.body)
                        .foregroundStyle(NookTheme.textStrong)
                        .lineLimit(2)
                    HStack(spacing: NookTheme.Spacing.sm) {
                        Text(detail).lineLimit(1)
                        ForEach(issue.labels.prefix(3), id: \.self) { NookTag($0) }
                    }
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
                }
                Spacer(minLength: NookTheme.Spacing.sm)
                if linked {
                    Image(icon: "sparkles")
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.iris)
                        .nookTip(tr("issues.linkedSession"))
                        .accessibilityLabel(tr("issues.linkedSession"))
                }
            }
            .padding(.horizontal, NookTheme.Spacing.md)
            .padding(.vertical, NookTheme.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hoverRowFill($hovering, selected: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
    }

    private var detail: String {
        var parts = [issue.reference]
        if !issue.status.isEmpty { parts.append(issue.status) }
        if let updated = issue.updated { parts.append(tr("issues.updated", AgentFormat.short(Date().timeIntervalSince(updated)))) }
        return parts.joined(separator: " · ")
    }
}

/// Filters: the state, the source, the repository or project, a label and an assignee.
struct IssueFilterMenu: View {
    @Binding var filter: IssueFilter
    let facets: IssueFacets

    private var count: Int {
        [filter.state != .open, filter.source != nil, filter.container != nil, filter.label != nil, filter.assignee != nil].count(where: { $0 })
    }

    var body: some View {
        ComposerDropdown(width: 300, scrolls: true) {
            PullRequestToolbarButton(symbol: "line.3.horizontal.decrease", title: tr("issues.filters"), badge: count, active: count > 0)
        } content: {
            DropdownHeader(title: tr("issues.filter.state"))
            ForEach(IssueStateFilter.allCases) { state in
                DropdownRow(symbol: state == .closed ? "checkmark.circle" : "smallcircle.filled.circle", title: tr("issues.filter.state." + state.rawValue),
                            chosen: filter.state == state, staysOpen: true) { filter.state = state }
            }
            if facets.sources.count > 1 {
                DropdownDivider()
                DropdownHeader(title: tr("issues.filter.source"))
                choice(tr("issues.filter.any"), chosen: filter.source == nil) { filter.source = nil }
                ForEach(facets.sources) { source in
                    DropdownRow(site: source.domain, title: source.name, chosen: filter.source == source, staysOpen: true) {
                        filter.source = filter.source == source ? nil : source
                    }
                }
            }
            section(tr("issues.filter.repository"), symbol: "folder", values: facets.containers, chosen: $filter.container)
            section(tr("issues.filter.label"), symbol: "tag", values: facets.labels, chosen: $filter.label)
            section(tr("issues.filter.assignee"), symbol: "person", values: facets.assignees, chosen: $filter.assignee)
        }
    }

    private func choice(_ title: String, chosen: Bool, action: @escaping () -> Void) -> some View {
        DropdownRow(symbol: "circle.dashed", title: title, chosen: chosen, staysOpen: true, action: action)
    }

    @ViewBuilder
    private func section(_ title: String, symbol: String, values: [String], chosen: Binding<String?>) -> some View {
        if !values.isEmpty {
            DropdownDivider()
            DropdownHeader(title: title)
            choice(tr("issues.filter.any"), chosen: chosen.wrappedValue == nil) { chosen.wrappedValue = nil }
            ForEach(values, id: \.self) { value in
                DropdownRow(symbol: symbol, title: value, chosen: chosen.wrappedValue?.caseInsensitiveCompare(value) == .orderedSame, staysOpen: true) {
                    chosen.wrappedValue = chosen.wrappedValue == value ? nil : value
                }
            }
        }
    }
}

/// Saved views: the filters kept under a name, one click away; "Save current view" names the filter as it is now.
struct IssueViewsMenu: View {
    @ObservedObject var store: IssueStore
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        ComposerDropdown(width: 260, scrolls: true) {
            PullRequestToolbarButton(symbol: "bookmark", title: tr("issues.views"), badge: 0,
                                     active: store.savedViews.contains { $0.filter == store.filter })
        } content: {
            if store.savedViews.isEmpty {
                ListEmptyNote(tr("issues.views.empty"), padding: NookTheme.Spacing.md)
            }
            ForEach(store.savedViews) { view in
                DropdownRow(symbol: "bookmark", title: view.name, chosen: view.filter == store.filter) { store.filter = view.filter }
                    .contextMenu {
                        Button(tr("issues.views.delete"), role: .destructive) { store.deleteView(view.id) }
                    }
            }
            DropdownDivider()
            if naming {
                HStack(spacing: NookTheme.Spacing.xs) {
                    NookSearchField(prompt: tr("issues.views.name"), text: $name, onSubmit: save, symbol: "bookmark")
                    SmallPrimaryButton(title: tr("button.save"), action: save)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, NookTheme.Spacing.md)
                .padding(.vertical, NookTheme.Spacing.xs)
            } else {
                DropdownRow(symbol: "plus", title: tr("issues.views.save"), staysOpen: true) { naming = true }
                    .disabled(!store.filter.isActive)
            }
            if let current = store.savedViews.first(where: { $0.filter == store.filter }) {
                DropdownRow(symbol: "trash", title: tr("issues.views.deleteNamed", current.name)) { store.deleteView(current.id) }
            }
        }
    }

    private func save() {
        store.saveView(named: name)
        name = ""
        naming = false
    }
}
