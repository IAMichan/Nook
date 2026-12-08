import SwiftUI
import AppKit

/// A permission request from an agent: what it wants (the whole command or the whole change), how risky that looks, and
/// the buttons to decide. The notch and the Agents list show it as a card; a conversation as a row of its timeline
/// (`inline`), the request lined up with the work lines above it.
struct ApprovalView: View {
    let approval: AgentApproval
    /// Other requests waiting behind this one.
    var more = 0
    /// Fixed palette for the dark notch and the window alike.
    var maxHeight: CGFloat? = nil
    /// In a conversation: no card, the mark in the work lines' column and the words under it indented to theirs.
    var inline = false
    let onDecide: (ApprovalDecision) -> Void
    /// Allow with the secret typed in the field (only for a secret Nook does not keep yet).
    var onSecret: ((BridgeSecretAnswer) -> Void)? = nil
    /// Deny and tell the agent why, or what to do instead (see `ProviderCapabilities.denyReason`). Nil where the
    /// request has nobody to read a reason.
    var onDenyWithReason: ((String) -> Void)? = nil
    /// Send a waiting message to another chat instead (`ApprovalCenter.retarget`). Nil where the request cannot.
    var onRetarget: ((ChatRecipientChoice) -> Void)? = nil
    @State private var secretValue = ""
    @State private var rememberSecret = false
    @State private var writingReason = false
    @State private var reason = ""
    @FocusState private var reasonFocused: Bool

    /// Only a pull request request is drawn as one: any other text with an arrow in it ("WhatsApp → Anna: …") is not.
    private var prPreview: PullRequestApprovalPreview? {
        isPullRequest ? PullRequestApprovalPreview.parse(approval.command) : nil
    }

    private var isPullRequest: Bool {
        BridgeTool.named(approval.tool) == .pullRequestCreate
    }

    private var effectiveMaxHeight: CGFloat {
        if let maxHeight { return maxHeight }
        if isPullRequest || approval.action != nil { return 260 }
        if !approval.diff.isEmpty { return 280 }
        if approval.prose { return 240 }
        return 180
    }

    var body: some View {
        Group {
            if inline { inlineBody } else { cardBody }
        }
        .background(keyboardShortcuts)
        // A typed secret belongs to its own request only.
        .onChange(of: approval.id) {
            secretValue = ""
            rememberSecret = false
            writingReason = false
            reason = ""
        }
    }

    /// In a conversation, where the composer was, in the shape of the stopped marker and the usage limit card: a pill
    /// between two hairlines that says what the agent wants, then one quiet card with why, the whole command, and a
    /// row with what Always reaches beside compact buttons (Allow the one main action).
    private var inlineBody: some View {
        VStack(spacing: NookTheme.Spacing.sm) {
            HairlineMarker(fixed: false, trailing: NookTheme.Spacing.lg) {
                headerIcon.frame(width: 14, height: 14)
                inlineTitle
            }
            if let secret = approval.secret {
                secretForm(secret, fill: NookTheme.well, stroke: secret.warning ? NookTheme.coral.opacity(0.35) : NookTheme.fieldStroke,
                           radius: NookTheme.Radius.card)
            } else {
                inlineCard
            }
        }
        .padding(.vertical, NookTheme.Spacing.xs)
    }

    /// The inline request's card: why, the whole command, what Always reaches and the buttons.
    private var inlineCard: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            // Why it asks comes first, except for a Nook action: there the step itself leads and the note on how
            // Nook runs it follows quietly, as on the notch card.
            if !approval.note.isEmpty, approval.action == nil { inlineNote }
            content
            if !approval.note.isEmpty, approval.action != nil { inlineNote }
            secretField
            reasonField
            ViewThatFits(in: .horizontal) {
                HStack(spacing: NookTheme.Spacing.sm) {
                    scopeCaption
                    Spacer(minLength: NookTheme.Spacing.sm)
                    inlineActions(folded: false).fixedSize()
                }
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                    scopeCaption
                    inlineActions(folded: false).frame(maxWidth: .infinity, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                    scopeCaption
                    inlineActions(folded: true).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.leading, NookTheme.Spacing.md)
        .padding(.trailing, NookTheme.Spacing.xs)
        .padding(.vertical, NookTheme.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground(NookTheme.well, stroke: approval.danger ? NookTheme.coral.opacity(0.35) : NookTheme.fieldStroke,
                        radius: NookTheme.Radius.card)
    }

    /// A request for a secret as its own form (`SecretRequestForm`), the typed value kept here so it goes with the request.
    private func secretForm(_ secret: SecretRequestPreview, fill: Color, stroke: Color, radius: CGFloat) -> some View {
        let field: String? = approval.secretName != nil && onSecret != nil
            ? (approval.secretKeepable ? tr("bridge.approval.secretField", secret.title) : tr("secrets.sudo.field"))
            : nil
        return SecretRequestForm(secret: secret, fieldPlaceholder: field, signInURL: approval.signInURL,
                                 keepable: approval.secretKeepable, fill: fill, stroke: stroke, radius: radius,
                                 value: $secretValue, remember: $rememberSecret, onAllow: allow, onDeny: deny)
    }

    private var inlineNote: some View {
        Text(approval.note)
            .font(NookTheme.TextStyle.detail)
            .foregroundStyle(approval.danger ? NookTheme.coralSoft
                : approval.action != nil ? NookTheme.textTertiary : NookTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Claude wants to run Bash · 2 more" on one line, cut short where the pill runs out of room.
    private var inlineTitle: some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            Text(approval.title)
                .foregroundStyle(NookTheme.textStrong)
                .truncationMode(.middle)
            if more > 0 {
                Text("· " + tr("ws.approval.more", more))
                    .foregroundStyle(NookTheme.textTertiary)
                    .fixedSize()
            }
        }
        .font(NookTheme.TextStyle.caption)
        .lineLimit(1)
    }

    /// The approval's buttons at the usage limit card's size: the extras as quiet buttons (in a "…" menu when
    /// `folded`), Deny, and Allow as the one white button.
    private func inlineActions(folded: Bool) -> some View {
        HStack(spacing: NookTheme.Spacing.xxs) {
            if folded {
                if !extraActions.isEmpty { NookMoreMenu(actions: extraActions, size: 24) }
            } else {
                ForEach(Array(extraActions.enumerated()), id: \.offset) { _, action in
                    NookGhostButton(title: action.label, compact: true, height: 24, action: action.perform)
                }
            }
            NookGhostButton(title: tr("button.deny"), compact: true, height: 24) { deny() }
            SmallPrimaryButton(title: tr("button.allow"), compact: true) { allow() }
                .padding(.leading, NookTheme.Spacing.xxs)
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        if let secret = approval.secret {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                HStack(spacing: NookTheme.Spacing.sm) {
                    headerIcon.frame(width: 14, height: 14)
                    inlineTitle
                }
                .padding(.horizontal, NookTheme.Spacing.xs)
                secretForm(secret, fill: NookTheme.surface, stroke: secret.warning ? NookTheme.coral.opacity(0.35) : NookTheme.fieldStroke,
                           radius: NookTheme.Radius.panel)
            }
        } else {
            plainCardBody
        }
    }

    private var plainCardBody: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: NookTheme.Spacing.md) {
                    titleBlock.frame(minWidth: 0, idealWidth: 180, maxWidth: .infinity, alignment: .leading)
                    actions.fixedSize()
                }
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    titleBlock
                    actions
                }
            }
            content
            secretField
            reasonField
            scopeCaption
        }
        .padding(NookTheme.Spacing.lg)
        .cardBackground(NookTheme.surface, stroke: approval.danger ? NookTheme.coral.opacity(0.35) : NookTheme.amber.opacity(0.25),
                        radius: NookTheme.Radius.panel)
    }

    /// A text field's fill: the field, on the inline card's well and on the notch card's surface alike.
    private var fieldFill: Color { NookTheme.field }

    /// The command, change or text: the field on the inline card's well, the well on the notch card's surface.
    private var blockFill: Color { inline ? NookTheme.field : NookTheme.well }

    private var titleBlock: some View {
        HStack(alignment: .top, spacing: NookTheme.Spacing.sm) {
            headerIcon
                .frame(width: 18, height: 18)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: NookTheme.Spacing.sm) {
                    Text(approval.title)
                        .font(NookTheme.TextStyle.strong)
                        .foregroundStyle(NookTheme.paper)
                        .fixedSize(horizontal: false, vertical: true)
                    if more > 0 {
                        Text(tr("ws.approval.more", more)).font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary)
                    }
                }
                if !approval.note.isEmpty {
                    Text(approval.note)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(approval.danger ? NookTheme.coralSoft : NookTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var headerIcon: some View {
        if let action = approval.action, action.source != nil {
            StepSourceIcon(source: action.source, size: 14)
        } else if isPullRequest {
            NookSymbol(PullRequestIcon.generic, size: 14)
                .foregroundStyle(NookTheme.amber)
        } else if !approval.diff.isEmpty {
            Image(icon: "pencil.line")
                .font(NookTheme.font(13, .semibold))
                .foregroundStyle(NookTheme.amber)
        } else if approval.secret != nil {
            Image(icon: "key.fill")
                .font(NookTheme.font(12, .semibold))
                .foregroundStyle(NookTheme.amber)
        } else if approval.danger {
            Image(icon: "exclamationmark.triangle.fill")
                .font(NookTheme.font(13, .semibold))
                .foregroundStyle(NookTheme.coral)
        } else {
            Image(icon: "terminal.fill")
                .font(NookTheme.font(13, .semibold))
                .foregroundStyle(NookTheme.amber)
        }
    }

    /// Where the value of a secret Nook does not keep yet is typed or pasted: hidden, and gone with the request.
    @ViewBuilder
    private var secretField: some View {
        if let name = approval.secretName, onSecret != nil {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                HStack(spacing: NookTheme.Spacing.md) {
                    Image(icon: "key.fill").foregroundStyle(NookTheme.textTertiary)
                    SecureField(approval.secretKeepable ? tr("bridge.approval.secretField", name) : tr("secrets.sudo.field"),
                                text: $secretValue)
                        .textFieldStyle(.plain)
                        .font(NookTheme.TextStyle.body)
                        .padding(.horizontal, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
                        .frame(minWidth: 160)
                        .frame(height: 30)
                        .cardBackground(fieldFill, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.control)
                        .onSubmit(allow)
                }
                if approval.secretKeepable {
                    Toggle(tr("bridge.secret.prompt.remember"), isOn: $rememberSecret)
                        .toggleStyle(.checkbox)
                        .font(NookTheme.TextStyle.caption)
                }
            }
        }
    }

    /// What "Always" would allow and how far it reaches, before it is pressed (`PermissionScope`).
    @ViewBuilder
    private var scopeCaption: some View {
        if approval.canAlways, let scope = approval.alwaysScope {
            Label(tr("approval.scope.always", scope), icon: "checkmark.shield")
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One keystroke decides: ⌘↩ allows, ⇧⌘↩ always allows, ⌘. denies. Not plain letters, which would land in the composer.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("") { allow() }.keyboardShortcut(.return, modifiers: .command)
            Button("") { deny() }.keyboardShortcut(".", modifiers: .command)
            if approval.canAlways { Button("") { onDecide(.always) }.keyboardShortcut(.return, modifiers: [.command, .shift]) }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Where the reason for a denial is typed: Return denies with it, Escape closes it again.
    @ViewBuilder
    private var reasonField: some View {
        if writingReason, onDenyWithReason != nil {
            HStack(spacing: NookTheme.Spacing.md) {
                Image(icon: "text.bubble").foregroundStyle(NookTheme.textTertiary)
                TextField(tr("approval.denyReason.placeholder"), text: $reason, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(NookTheme.TextStyle.body)
                    .lineLimit(1...4)
                    .focused($reasonFocused)
                    .padding(.horizontal, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
                    .padding(.vertical, NookTheme.Spacing.xs + NookTheme.Spacing.xxs)
                    .frame(minWidth: 160, minHeight: 30)
                    .cardBackground(fieldFill, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.control)
                    .onSubmit(deny)
                    .onExitCommand {
                        writingReason = false
                        reason = ""
                    }
            }
            .onAppear { reasonFocused = true }
        }
    }

    /// Deny: with the typed reason when there is one.
    private func deny() {
        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if writingReason, let onDenyWithReason, !text.isEmpty {
            reason = ""
            writingReason = false
            onDenyWithReason(text)
        } else {
            onDecide(.deny)
        }
    }

    /// Allow: with the typed secret when there is one, otherwise as usual (Nook then asks for the value itself).
    private func allow() {
        let value = secretValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if approval.secretName != nil, let onSecret, !value.isEmpty {
            secretValue = ""
            onSecret(BridgeSecretAnswer(value: value, remember: approval.secretKeepable && rememberSecret))
        } else {
            onDecide(.allow)
        }
    }

    private var actions: some View {
        NookNoticeActions(
            primary: NookNoticeAction(tr("button.allow")) { allow() },
            secondary: NookNoticeAction(tr("button.deny")) { deny() },
            extra: extraActions
        )
    }

    /// Everything besides Allow and Deny: Always, deny with a reason, in a terminal, and the secret's sign-in page.
    private var extraActions: [NookNoticeAction] {
        (approval.canAlways ? [NookNoticeAction(tr("button.always")) { onDecide(.always) }] : [])
            + (onDenyWithReason != nil && !writingReason
                ? [NookNoticeAction(tr("approval.denyReason")) { writingReason = true }] : [])
            + (approval.canTerminal ? [NookNoticeAction(tr("approval.inTerminal")) { onDecide(.terminal) }] : [])
            // The page where the secret is found or made, as the agent named it (http or https only).
            + (approval.signInURL.map { url in [NookNoticeAction(tr("secrets.signIn.open")) { NSWorkspace.shared.open(url) }] } ?? [])
    }

    @ViewBuilder
    private var content: some View {
        if let action = approval.action {
            actionCard(action)
        } else if let pr = prPreview {
            pullRequestCard(pr)
        } else if approval.prose {
            // A pull request, a brief or a message: read as the text it is, headings and lists included.
            ScrollView(showsIndicators: true) {
                MarkdownView(text: approval.command, size: 13)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, NookTheme.Spacing.md)
            .padding(.vertical, NookTheme.Spacing.sm)
            .frame(maxHeight: effectiveMaxHeight)
            .roundedBackground(blockFill, radius: NookTheme.Radius.card)
            .roundedStroke(NookTheme.wash.opacity(0.06), radius: NookTheme.Radius.card)
        } else if approval.diff.isEmpty {
            // The whole command: scrolled, never cut off.
            HStack(alignment: .top, spacing: NookTheme.Spacing.sm) {
                Text("$")
                    .font(NookTheme.mono(11.5, .bold))
                    .foregroundStyle(NookTheme.amber)
                ScrollView(showsIndicators: true) {
                    Text(approval.command)
                        .font(NookTheme.mono(11.5))
                        .foregroundStyle(NookTheme.paper)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, NookTheme.Spacing.md)
            .padding(.vertical, NookTheme.Spacing.sm)
            .frame(maxHeight: effectiveMaxHeight)
            .roundedBackground(blockFill, radius: NookTheme.Radius.card)
            .roundedStroke(NookTheme.wash.opacity(0.06), radius: NookTheme.Radius.card)
        } else {
            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(approval.diff) { line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(NookTheme.mono(11))
                            .foregroundStyle(line.kind == .context ? NookTheme.textTertiary : NookTheme.paper)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.kind == .context ? Color.clear : line.color)
                    }
                }
                .textSelection(.enabled)
            }
            .padding(.horizontal, NookTheme.Spacing.md)
            .padding(.vertical, NookTheme.Spacing.sm)
            .frame(maxHeight: effectiveMaxHeight)
            .roundedBackground(blockFill, radius: NookTheme.Radius.card)
            .roundedStroke(NookTheme.wash.opacity(0.06), radius: NookTheme.Radius.card)
        }
    }

    /// A Nook action as Nook Chat's plan step shows it: where it goes with the app's icon and the warning tag, then what
    /// it does in plain text (a message exactly as it will be sent, no Markdown), then any other argument by name.
    private func actionCard(_ action: ApprovalActionPreview) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            if action.lead != nil || !action.tag.isEmpty {
                HStack(spacing: NookTheme.Spacing.sm) {
                    if let lead = action.lead {
                        // A message: where it goes is a dropdown, so you can send it to another chat before you allow it.
                        if action.message != nil, let onRetarget {
                            ApprovalChatPicker(action: action, lead: lead, onPick: onRetarget)
                        } else {
                            if action.source != nil { StepSourceIcon(source: action.source) }
                            Text(lead)
                                .font(NookTheme.TextStyle.label)
                                .foregroundStyle(NookTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: NookTheme.Spacing.sm)
                    if !action.tag.isEmpty { NookTag(action.tag, tint: action.tone.color) }
                }
            }
            // A short step hugs its own height; only a long one scrolls. `ViewThatFits` and a bare scroll view both
            // took the full maximum, so a one-line click sat in the middle of a tall empty card.
            ScrollView(showsIndicators: true) { actionDetails(action) }
                .frame(maxHeight: effectiveMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.vertical, NookTheme.Spacing.sm)
        .roundedBackground(blockFill, radius: NookTheme.Radius.card)
        .roundedStroke(NookTheme.wash.opacity(0.06), radius: NookTheme.Radius.card)
    }

    /// What it does, then every other argument as a compact two-column list: the names in one quiet column, the values
    /// lined up beside them, so a few short arguments take a line each instead of two.
    private func actionDetails(_ action: ApprovalActionPreview) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            Text(action.body)
                .font(NookTheme.TextStyle.body)
                .foregroundStyle(NookTheme.paper)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !action.fields.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: NookTheme.Spacing.md,
                     verticalSpacing: NookTheme.Spacing.xxs) {
                    ForEach(action.fields) { field in
                        GridRow {
                            Text(field.label)
                                .font(NookTheme.TextStyle.caption)
                                .foregroundStyle(NookTheme.textTertiary)
                                .gridColumnAlignment(.leading)
                            Text(field.value)
                                .font(NookTheme.TextStyle.detail)
                                .foregroundStyle(NookTheme.textStrong)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private func pullRequestCard(_ pr: PullRequestApprovalPreview) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            // Branch flow bar
            HStack(spacing: NookTheme.Spacing.xs) {
                if !pr.repository.isEmpty {
                    HStack(spacing: NookTheme.Spacing.xs) {
                        Image(icon: "shippingbox.fill")
                            .font(NookTheme.font(10, .medium))
                            .foregroundStyle(NookTheme.textTertiary)
                        Text(pr.repository)
                            .font(NookTheme.font(11, .medium))
                            .foregroundStyle(NookTheme.textSecondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .roundedBackground(inline ? NookTheme.well : NookTheme.field, radius: NookTheme.Radius.chip)
                }

                HStack(spacing: 5) {
                    Image(icon: "arrow.triangle.branch")
                        .font(NookTheme.font(10, .semibold))
                        .foregroundStyle(NookTheme.amber)
                    Text(pr.sourceBranch)
                        .font(NookTheme.mono(11, .medium))
                        .foregroundStyle(NookTheme.paper)
                    Image(icon: "arrow.right")
                        .font(NookTheme.font(9, .bold))
                        .foregroundStyle(NookTheme.textTertiary)
                    Text(pr.targetBranch)
                        .font(NookTheme.mono(11, .medium))
                        .foregroundStyle(NookTheme.textSecondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .roundedBackground(inline ? NookTheme.well : NookTheme.field, radius: NookTheme.Radius.chip)

                if pr.isDraft {
                    NookTag(tr("agents.pr.state.draft"), tint: NookTheme.amber)
                }

                Spacer(minLength: 0)
            }

            if !pr.title.isEmpty {
                Text(pr.title)
                    .font(NookTheme.font(13.5, .bold))
                    .foregroundStyle(NookTheme.paper)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !pr.body.isEmpty {
                Divider().opacity(0.12)
                ScrollView(showsIndicators: true) {
                    MarkdownView(text: pr.body, size: 13)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: effectiveMaxHeight)
            }
        }
        .padding(NookTheme.Spacing.md)
        .roundedBackground(blockFill, radius: NookTheme.Radius.card)
        .roundedStroke(NookTheme.wash.opacity(0.06), radius: NookTheme.Radius.card)
    }
}

/// Where a waiting message goes ("WhatsApp → Lead"), as a dropdown with every chat Nook can write in, of every app and
/// searchable: picking one sends the same message there instead (`ApprovalCenter.retarget`).
private struct ApprovalChatPicker: View {
    let action: ApprovalActionPreview
    let lead: String
    let onPick: (ChatRecipientChoice) -> Void

    var body: some View {
        ComposerDropdown(width: 300) {
            HStack(spacing: NookTheme.Spacing.xs) {
                if action.source != nil { StepSourceIcon(source: action.source) }
                Text(lead)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.textStrong)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(icon: "chevron.down")
                    .font(NookTheme.font(9, .semibold))
                    .foregroundStyle(NookTheme.textTertiary)
            }
            .contentShape(Rectangle())
            .accessibilityLabel(lead + ", " + tr("bridge.approval.chat.change"))
        } content: {
            ApprovalChatList(current: action.chat, onPick: onPick)
        }
    }
}

private struct ApprovalChatList: View {
    let current: String?
    let onPick: (ChatRecipientChoice) -> Void
    @State private var query = ""
    @State private var all: [ChatRecipientChoice] = []

    private var shown: [ChatRecipientChoice] { ChatRecipientChoice.matches(query, in: all, limit: 40) }

    var body: some View {
        DropdownSearch(placeholder: tr("bridge.approval.chat.search"), text: $query) {
            if let first = shown.first { onPick(first) }
        }
        DropdownList(maxHeight: 300, emptyNote: shown.isEmpty ? tr("bridge.approval.chat.none") : nil) {
            ForEach(shown, id: \.id) { choice in
                DropdownRow(symbol: "bubble.left.fill", site: SourceBrand.domain(for: choice.app), title: choice.name,
                            detail: choice.detail.isEmpty ? choice.appName : choice.detail, chosen: choice.id == current) {
                    onPick(choice)
                }
            }
        }
        .onAppear { all = AppModel.shared.chatRecipients() }
    }
}

/// Parsed details from a pull request approval proposal
struct PullRequestApprovalPreview: Equatable {
    let repository: String
    let sourceBranch: String
    let targetBranch: String
    let isDraft: Bool
    let title: String
    let body: String

    static func parse(_ text: String) -> PullRequestApprovalPreview? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("→") || trimmed.contains("->") else { return nil }

        let components = trimmed.components(separatedBy: "\n\n")
        guard let firstLine = components.first,
              firstLine.contains("→") || firstLine.contains("->") else { return nil }

        let isDraft = firstLine.localizedCaseInsensitiveContains("draft")
        let cleanFirst = firstLine.replacingOccurrences(of: "· draft", with: "")
            .replacingOccurrences(of: "`", with: "")
        let arrow = cleanFirst.contains("→") ? "→" : "->"
        let parts = cleanFirst.components(separatedBy: arrow)
        guard parts.count == 2 else { return nil }

        let leftParts = parts[0].components(separatedBy: "·")
        let repo = leftParts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let head = (leftParts.count > 1 ? leftParts[1] : leftParts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)

        var prTitle = ""
        var bodyIndex = 1
        if components.indices.contains(1) {
            var rawTitle = components[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTitle.hasPrefix("**") && rawTitle.hasSuffix("**") && rawTitle.count >= 4 {
                rawTitle = String(rawTitle.dropFirst(2).dropLast(2))
            }
            prTitle = rawTitle
            bodyIndex = 2
        }

        let bodyLines = components.dropFirst(bodyIndex).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)

        return PullRequestApprovalPreview(
            repository: repo,
            sourceBranch: head,
            targetBranch: base,
            isDraft: isDraft,
            title: prTitle,
            body: bodyLines
        )
    }
}
