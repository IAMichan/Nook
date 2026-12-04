import SwiftUI

// Issues on the phone (docs/COMPANION.md, "Issues"): the Mac's list from every forge and tracker it reads, one tap from
// its pull requests. Read-only: an issue opens in the browser, and a session for it starts on the Mac.

/// The row above the pull requests that leads to the issues, with how many open ones are assigned to you.
struct IssuesLinkRow: View {
    @EnvironmentObject private var client: CompanionClient
    let open: () -> Void

    var body: some View {
        let assigned = client.issues.filter { $0.isOpen && $0.involvement.contains("assigned") }.count
        Button(action: open) {
            HStack(spacing: Theme.Spacing.md) {
                Image(icon: "smallcircle.filled.circle").foregroundStyle(Theme.textSecondary)
                Text("Issues").font(Theme.TextStyle.strong).foregroundStyle(Theme.paper)
                Spacer(minLength: 0)
                if assigned > 0 {
                    Text(verbatim: "\(assigned)").font(Theme.TextStyle.label).monospacedDigit().foregroundStyle(Theme.amber)
                }
                Image(icon: "chevron.right").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress(radius: 0))
        .panelCard()
        .task { await client.loadIssues() }
    }
}

/// The Mac's issues: chips for your part in them, a search, and rows grouped by repository or project. A tap opens the
/// issue in the browser.
struct IssueListView: View {
    @EnvironmentObject private var client: CompanionClient
    @Environment(\.openURL) private var openURL
    @State private var query = ""
    @State private var involvement: String?
    @State private var showsClosed = false
    @State private var loaded = false

    private static let involvements = ["assigned", "mentioned", "created"]

    private var shown: [IssueDigest] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        return client.issues.filter { issue in
            guard showsClosed || issue.isOpen else { return false }
            if let involvement, !issue.involvement.contains(involvement) { return false }
            guard !words.isEmpty else { return true }
            let text = [issue.title, issue.reference, issue.container, issue.status ?? "", (issue.labels ?? []).joined(separator: " ")]
                .joined(separator: " ").lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    private var groups: [(key: String, issues: [IssueDigest])] {
        var order: [String] = []
        var byKey: [String: [IssueDigest]] = [:]
        for issue in shown {
            let key = issue.container.isEmpty ? issue.source : issue.container
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(issue)
        }
        return order.map { ($0, byKey[$0] ?? []) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.md) {
                chips
                HStack(spacing: Theme.Spacing.sm) {
                    NookSearchField(prompt: String(localized: "Search issues"), text: $query)
                    Toggle(String(localized: "Closed"), isOn: $showsClosed).toggleStyle(.button).font(Theme.TextStyle.label)
                }
                if shown.isEmpty {
                    if loaded || client.phase != .connected {
                        WSEmptyState(symbol: "checkmark.circle", title: String(localized: "No issues"),
                                     message: String(localized: "Issues from your forges and trackers in Nook on your Mac show up here."))
                    } else {
                        ProgressView().controlSize(.large).frame(maxWidth: .infinity).padding(.top, Theme.Spacing.xxxl)
                    }
                }
                ForEach(groups, id: \.key) { group in
                    SectionHeader(title: group.key, count: group.issues.count)
                    VStack(spacing: 0) {
                        ForEach(Array(group.issues.enumerated()), id: \.element.id) { index, issue in
                            if index > 0 { NookDivider(inset: Theme.Spacing.lg + 22 + Theme.Spacing.md, tint: Theme.hairline) }
                            Button {
                                if let url = URL(string: issue.url) { openURL(url) }
                            } label: {
                                IssueDigestRow(issue: issue)
                            }
                            .buttonStyle(RowPress(radius: 0))
                            .contextMenu {
                                if let url = URL(string: issue.url) {
                                    Button { UIPasteboard.general.url = url; Haptics.success() } label: { Label("Copy link", systemImage: "link") }
                                }
                            }
                        }
                    }
                    .panelCard()
                }
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.vertical, Theme.Spacing.lg)
        }
        .refreshable { await client.loadIssues() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { SheetTitle(title: String(localized: "Issues")) } }
        .screen()
        .task {
            await client.loadIssues()
            loaded = true
        }
    }

    private var chips: some View {
        let open = client.issues.filter(\.isOpen)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.xs) {
                NookFilterChip(title: String(localized: "All"), count: open.count, selected: involvement == nil) {
                    Haptics.tap()
                    involvement = nil
                }
                ForEach(Self.involvements, id: \.self) { kind in
                    NookFilterChip(title: Self.title(kind), count: open.filter { $0.involvement.contains(kind) }.count,
                                   selected: involvement == kind) {
                        Haptics.tap()
                        involvement = involvement == kind ? nil : kind
                    }
                }
            }
        }
    }

    private static func title(_ involvement: String) -> String {
        switch involvement {
        case "assigned": return String(localized: "Assigned")
        case "mentioned": return String(localized: "Mentioned")
        default: return String(localized: "Created")
        }
    }
}

/// One issue in the phone's list: its state, title, and under it the reference, status and when it last changed.
private struct IssueDigestRow: View {
    let issue: IssueDigest

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Image(icon: issue.isOpen ? "smallcircle.filled.circle" : "checkmark.circle")
                .foregroundStyle(issue.isOpen ? Theme.textSecondary : Theme.mint)
                .frame(width: 22)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(issue.title.isEmpty ? issue.reference : issue.title)
                    .font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: Theme.Spacing.xs) {
                    Text(verbatim: issue.reference).lineLimit(1).layoutPriority(2)
                    if let status = issue.status { Text(verbatim: "· " + status).lineLimit(1).layoutPriority(1) }
                    if let updated = issue.updated {
                        Text(verbatim: "· " + AgentRow.age(Date().timeIntervalSince1970 - updated)).lineLimit(1).fixedSize()
                    }
                    if issue.linked == true {
                        Image(icon: "sparkles").foregroundStyle(Theme.iris)
                    }
                }
                .font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md + Theme.Spacing.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
