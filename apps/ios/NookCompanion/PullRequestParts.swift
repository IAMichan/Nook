import SwiftUI

// The parts of the Pull requests page that came with `CompanionFeature.pullActions` (docs/COMPANION.md, "Pull
// requests"): label chips, the review decision as a word, the Summary's side info and the Conversation tab with its
// threads, as the Mac's `PullRequestRow`, `PullRequestDetailView+Summary` and `PullRequestConversationView` show them.

/// A pull request's labels as the Mac's `LabelChip`s: a colored dot and the name in a quiet outline, at most `limit`
/// with "+2" for the rest.
struct PullLabels: View {
    let labels: [String]
    let colors: [String: String]
    var limit = Int.max

    var body: some View {
        let shown = Array(labels.prefix(limit))
        ViewThatFits(in: .horizontal) {
            row(shown, rest: labels.count - shown.count)
            row(Array(shown.prefix(1)), rest: labels.count - 1)
        }
    }

    private func row(_ names: [String], rest: Int) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            ForEach(names, id: \.self) { name in
                HStack(spacing: Theme.Spacing.xs) {
                    Circle().fill(Color(hexString: colors[name]) ?? Theme.textTertiary).frame(width: 7, height: 7)
                    Text(verbatim: name).lineLimit(1)
                }
                .font(Theme.TextStyle.caption)
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, 1)
                .background(Theme.shape(Theme.Radius.chip).strokeBorder(Theme.line2))
            }
            if rest > 0 {
                Text(verbatim: "+\(rest)").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// What the reviews decided, as the Mac's row says it: approved, changes requested, or review required.
struct PullReviewWord: View {
    let review: String

    init?(review: String) {
        guard ["approved", "changesRequested", "required"].contains(review) else { return nil }
        self.review = review
    }

    var body: some View {
        switch review {
        // The Mac's review marks (`PullRequestIcon.Review`): a seal, a speech bubble, an eye.
        case "approved": Label(String(localized: "Approved"), icon: "checkmark.seal.fill").foregroundStyle(Theme.mint)
        case "changesRequested": Label(String(localized: "Changes requested"), icon: "exclamationmark.bubble.fill").foregroundStyle(Theme.amber)
        default: Label(String(localized: "Review required"), icon: "eye").foregroundStyle(Theme.textSecondary)
        }
    }
}

/// Where an open pull request stands (`PullList.standing`), as a mark and a short phrase in its color: coral for what
/// blocks it, amber for what waits on you, mint when it can merge, grey for what it waits on.
struct PullStandingWord: View {
    let standing: PullList.Standing

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(icon: symbol).font(Theme.font(11, .semibold))
            Text(word).lineLimit(1)
        }
        .font(Theme.TextStyle.label)
        .foregroundStyle(tint)
        .accessibilityElement(children: .combine)
    }

    var word: String {
        switch standing {
        case .draft: return String(localized: "Draft")
        case .conflict: return String(localized: "Conflicts")
        case .failing: return String(localized: "Checks fail")
        case .changesRequested: return String(localized: "Changes requested")
        case .yourReview: return String(localized: "Your review")
        case .running: return String(localized: "Checks running")
        case .ready: return String(localized: "Ready to merge")
        case .awaitingReview: return String(localized: "Waiting for review")
        }
    }

    private var symbol: String {
        switch standing {
        case .draft: return PullRequestMark.draft.symbol
        case .conflict: return "exclamationmark.triangle.fill"
        case .failing: return "xmark.circle.fill"
        case .changesRequested: return "exclamationmark.bubble.fill"
        case .yourReview: return "eye.fill"
        case .running: return "smallcircle.filled.circle"
        case .ready: return "checkmark.circle.fill"
        case .awaitingReview: return "eye"
        }
    }

    private var tint: Color {
        switch standing {
        case .conflict, .failing: return Theme.coral
        case .changesRequested, .yourReview: return Theme.amber
        case .ready: return Theme.mint
        case .draft, .running, .awaitingReview: return Theme.textSecondary
        }
    }
}

/// The top of a pull request's Summary, as the forge's merge box: one line each for the reviews, the checks, the branch
/// and the merge, each with its mark, what it means, and the one thing to do about it (open the checks, update the
/// branch), so you see at once what stands between it and a merge.
struct PullStatusCard: View {
    let detail: PullDetailDigest
    let canUpdate: Bool
    let update: () -> Void
    let openChecks: () -> Void

    private struct Line: Identifiable {
        let id: String
        let symbol: String
        let tint: Color
        let text: String
        var detail: String? = nil
        var action: (title: String, run: () -> Void)? = nil
    }

    private var isOpen: Bool { detail.state == "open" || detail.state == "draft" }

    private var lines: [Line] {
        var lines: [Line] = []
        // Reviews: who decided what, then who has not answered yet.
        let approved = detail.verdicts.filter(\.approved).map(\.author)
        let changes = detail.verdicts.filter { !$0.approved }.map(\.author)
        if !changes.isEmpty {
            lines.append(Line(id: "changes", symbol: "exclamationmark.bubble.fill", tint: Theme.amber,
                              text: String(localized: "Changes requested"), detail: changes.joined(separator: ", ")))
        }
        if !approved.isEmpty {
            lines.append(Line(id: "approved", symbol: "checkmark.seal.fill", tint: Theme.mint,
                              text: String(localized: "Approved"), detail: approved.joined(separator: ", ")))
        }
        if let waiting = detail.reviewers, !waiting.isEmpty, isOpen {
            lines.append(Line(id: "waiting", symbol: "eye", tint: Theme.textSecondary,
                              text: String(localized: "Waiting for review"), detail: waiting.joined(separator: ", ")))
        } else if detail.verdicts.isEmpty, isOpen {
            lines.append(Line(id: "noreview", symbol: "eye", tint: Theme.textTertiary, text: String(localized: "No reviews yet")))
        }
        // Checks: the worst first, with a way to them.
        let failing = detail.checks.count(where: { $0.outcome == "failing" })
        let running = detail.checks.count(where: { $0.outcome == "pending" })
        let total = detail.checks.count
        if total > 0 {
            let open = (title: String(localized: "Show checks"), run: openChecks)
            if failing > 0 {
                lines.append(Line(id: "checks", symbol: "xmark.circle.fill", tint: Theme.coral,
                                  text: String(localized: "\(failing) of \(total) checks fail"), action: open))
            } else if running > 0 {
                lines.append(Line(id: "checks", symbol: "smallcircle.filled.circle", tint: Theme.textSecondary,
                                  text: String(localized: "\(running) of \(total) checks running"), action: open))
            } else {
                lines.append(Line(id: "checks", symbol: "checkmark.circle.fill", tint: Theme.mint,
                                  text: String(localized: "All checks pass"), action: open))
            }
        }
        // The branch and the merge.
        if detail.behind == true, isOpen {
            lines.append(Line(id: "behind", symbol: PullRequestMark.behind, tint: Theme.amber,
                              text: String(localized: "Behind \(detail.baseBranch)"),
                              action: canUpdate ? (String(localized: "Update"), update) : nil))
        }
        if let auto = detail.autoMerge {
            lines.append(Line(id: "auto", symbol: "bolt.fill", tint: Theme.mint, text: String(localized: "Auto-merge is on"),
                              detail: auto.by.isEmpty ? nil : auto.by))
        }
        if isOpen {
            if let blocker = detail.blocker {
                lines.append(Line(id: "merge", symbol: "exclamationmark.circle", tint: Theme.amber, text: Self.blockerText(blocker)))
            } else if !detail.methods.isEmpty {
                // Mergeable, but "ready" only when nothing above holds it back: the forge may allow a merge with a
                // failing check or a request for changes that is not required.
                let clean = failing == 0 && running == 0 && changes.isEmpty
                lines.append(Line(id: "merge", symbol: PullRequestMark.merged.symbol, tint: clean ? Theme.mint : Theme.textSecondary,
                                  text: clean ? String(localized: "Ready to merge") : String(localized: "Can be merged")))
            }
        }
        return lines
    }

    var body: some View {
        let lines = lines
        if !lines.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                    if index > 0 { NookDivider(inset: Theme.Spacing.lg + 22, tint: Theme.hairline) }
                    HStack(spacing: Theme.Spacing.md) {
                        Image(icon: line.symbol).font(Theme.font(14, .semibold)).foregroundStyle(line.tint).frame(width: 22)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(line.text).font(Theme.TextStyle.strong).foregroundStyle(Theme.paper)
                            if let more = line.detail {
                                Text(verbatim: more).font(Theme.TextStyle.detail).foregroundStyle(Theme.textTertiary).lineLimit(2)
                            }
                        }
                        Spacer(minLength: Theme.Spacing.sm)
                        if let action = line.action {
                            NookGhostButton(title: action.title, compact: true, height: 32, action: action.run)
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.lg)
                    .frame(minHeight: 48)
                }
            }
            .padding(.vertical, Theme.Spacing.xs)
            .panelCard()
        }
    }

    static func blockerText(_ blocker: String) -> String {
        switch PullMergeBlocker(rawValue: blocker) {
        case .merged?: return String(localized: "Already merged.")
        case .closed?: return String(localized: "Closed without merging.")
        case .draft?: return String(localized: "A draft: mark it ready on your Mac or the forge first.")
        case .access?: return String(localized: "Your account cannot merge into this repository.")
        case .conflict?: return String(localized: "Conflicts with its base branch.")
        case .checks?: return String(localized: "Checks fail: merge it on your Mac if you are sure.")
        case nil: return String(localized: "Cannot be merged from your iPhone now.")
        }
    }
}

/// The Summary's side info on the Mac, as one card under the description: reviewers asked, assignees, labels,
/// milestone and the issues it closes (the reviews, checks, branch and auto-merge are in `PullStatusCard`).
struct PullSideInfo: View {
    let detail: PullDetailDigest

    /// It has something to show.
    static func shows(_ detail: PullDetailDigest) -> Bool {
        !(detail.assignees ?? []).isEmpty || !(detail.labels ?? []).isEmpty || detail.milestone != nil || !(detail.issues ?? []).isEmpty
    }

    var body: some View {
        if Self.shows(detail) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                if let people = detail.assignees, !people.isEmpty { row(String(localized: "Assignees"), people.joined(separator: ", ")) }
                if let labels = detail.labels, !labels.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        name(String(localized: "Labels"))
                        PullLabels(labels: labels, colors: detail.labelColors ?? [:], limit: 6)
                    }
                }
                if let milestone = detail.milestone { row(String(localized: "Milestone"), milestone) }
                if let issues = detail.issues, !issues.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        name(String(localized: "Closes"))
                        ForEach(issues) { issue in
                            Button {
                                if let link = issue.url.flatMap(URL.init(string:)) { UIApplication.shared.open(link) }
                            } label: {
                                Label {
                                    Text(verbatim: "#\(issue.number) \(issue.title)").lineLimit(2)
                                } icon: {
                                    Image(icon: issue.open ? "circle.dotted" : "checkmark.circle").foregroundStyle(issue.open ? Theme.mint : Theme.violet)
                                }
                                .font(Theme.TextStyle.detail).foregroundStyle(Theme.paper)
                            }
                            .buttonStyle(PressFade())
                            .disabled(issue.url == nil)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .card(padding: Theme.Spacing.lg)
        }
    }

    private func name(_ text: String) -> some View {
        Text(text).font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            name(title)
            Text(verbatim: value).font(Theme.TextStyle.detail).foregroundStyle(Theme.paper)
        }
    }
}

/// The Conversation tab, the Mac's `PullRequestConversationView` for a phone: the comments and reviews, then each thread
/// on a line with its replies, Reply and Resolve; a comment of your own at the end.
struct PullConversationView: View {
    @Environment(CompanionClient.self) private var client
    let detail: PullDetailDigest
    let mayAct: Bool
    let busy: Bool
    let send: (CompanionPullAction) async -> Void
    @State private var text = ""
    @State private var replying: PullDetailDigest.Thread?
    @State private var reply = ""
    @State private var showResolved = false

    private var notes: [PullDetailDigest.Note] { detail.conversation ?? [] }
    private var threads: [PullDetailDigest.Thread] { detail.threads ?? [] }
    private var resolvedCount: Int { threads.count(where: \.resolved) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) { content }
            .alert("Reply", isPresented: Binding(get: { replying != nil }, set: { if !$0 { replying = nil } })) {
                TextField("Your reply", text: $reply, axis: .vertical)
                Button("Send") {
                    let words = reply
                    let thread = replying?.id
                    reply = ""
                    Task { await send(CompanionPullAction(kind: .reply, body: words, thread: thread)) }
                }
                Button("Cancel", role: .cancel) { reply = "" }
            } message: {
                if let replying { Text(verbatim: "\(replying.path)\(replying.line.map { ":\($0)" } ?? "")") }
            }
    }

    @ViewBuilder
    private var content: some View {
        if notes.isEmpty && threads.isEmpty {
            Text("No comments yet.").font(Theme.TextStyle.body).foregroundStyle(Theme.textTertiary)
        }
        ForEach(notes) { note in
            NoteCard(note: note).equatable().card(padding: Theme.Spacing.lg)
        }
        if !threads.isEmpty {
            SectionHeader(title: String(localized: "Threads"), count: threads.count - resolvedCount)
            ForEach(threads.filter { showResolved || !$0.resolved }) { thread in threadCard(thread) }
            if resolvedCount > 0 {
                Button {
                    withAnimation(Theme.reveal) { showResolved.toggle() }
                } label: {
                    Text(showResolved ? String(localized: "Hide resolved threads") : String(localized: "Show \(resolvedCount) resolved threads"))
                        .font(Theme.TextStyle.label).foregroundStyle(Theme.textSecondary).frame(minHeight: 44)
                }
            }
        }
        if mayAct, client.pullAllows(detail, .note) {
            SessionComposer(text: $text, prompt: "Add a comment", minHeight: 44, lines: 1...8,
                            canSend: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, sending: busy) {
                let words = text
                Task {
                    await send(CompanionPullAction(kind: .note, body: words))
                    text = ""
                }
            }
            .padding(.top, Theme.Spacing.md)
        }
    }

    private func threadCard(_ thread: PullDetailDigest.Thread) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                Text(verbatim: (thread.path as NSString).lastPathComponent + (thread.line.map { ":\($0)" } ?? ""))
                    .font(Theme.TextStyle.code).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                if thread.resolved { Text("Resolved").font(Theme.TextStyle.caption).foregroundStyle(Theme.mint) }
                if thread.outdated { Text("Outdated").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary) }
                Spacer(minLength: 0)
            }
            ForEach(thread.comments) { note in NoteCard(note: note).equatable() }
            if mayAct {
                HStack(spacing: Theme.Spacing.lg) {
                    if thread.canReply, client.pullAllows(detail, .reply) {
                        Button { replying = thread } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    }
                    if thread.canResolve {
                        let kind: CompanionPullAction.Kind = thread.resolved ? .unresolve : .resolve
                        if client.pullAllows(detail, kind) {
                            Button { Task { await send(CompanionPullAction(kind: kind, thread: thread.id)) } } label: {
                                Label(thread.resolved ? String(localized: "Unresolve") : String(localized: "Resolve"),
                                      systemImage: thread.resolved ? "arrow.uturn.backward" : "checkmark.circle")
                            }
                            .disabled(busy)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .font(Theme.TextStyle.label).foregroundStyle(Theme.paper)
                .frame(minHeight: 44)
            }
        }
        .card(padding: Theme.Spacing.lg)
        .opacity(thread.resolved ? 0.7 : 1)
    }
}

/// One comment or review: who, when, the verdict, the words. Equatable, so typing in the comment field below does not
/// lay out every comment's text again.
private struct NoteCard: View, Equatable {
    let note: PullDetailDigest.Note

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.sm) {
                Text(verbatim: note.author).font(Theme.TextStyle.strong).foregroundStyle(Theme.paper).lineLimit(1)
                if let verdict = note.verdict { verdictMark(verdict) }
                Spacer(minLength: 0)
                if let date = note.date {
                    Text(AgentRow.age(Date().timeIntervalSince1970 - date)).font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
                }
            }
            if !note.body.isEmpty { RichMessageText(text: note.body) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func verdictMark(_ verdict: String) -> some View {
        switch verdict {
        case "APPROVED": Label("approved", systemImage: "checkmark.seal").font(Theme.TextStyle.caption).foregroundStyle(Theme.mint)
        case "CHANGES_REQUESTED":
            Label("asked for changes", systemImage: "exclamationmark.bubble").font(Theme.TextStyle.caption).foregroundStyle(Theme.amber)
        case "DISMISSED": Text("dismissed").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
        default: Text("reviewed").font(Theme.TextStyle.caption).foregroundStyle(Theme.textTertiary)
        }
    }
}
