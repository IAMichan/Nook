import SwiftUI
import AVKit

/// The fixed structure of each card: context, one sentence, at most one detail line, and at most two buttons.
struct CardView: View {
    let card: NookCard
    let onAction: (CardAction) -> Void
    let onVoice: () -> Void
    var onReply: (String) -> Void = { _ in }
    /// "@nook …" in a chat card's field: the message Nook writes for what was asked, put in the field to read first.
    var onDraft: ChatReplyField.Writer = { _, _ in throw NookError(tr("chats.draft.failed")) }
    var onChoose: (String, [String]) -> Void = { _, _ in }
    /// A chat bubble's attachment was clicked: the card stays open while the file opens.
    var onOpen: (ChatBubble) -> Void = { _ in }
    /// The field's text as an answer to one message of a message card's chat (the field quoted it).
    var onReplyTo: (String, ChatBubble) -> Void = { _, _ in }
    /// An emoji put on a message of a message card's chat (the one already yours takes it back).
    var onReact: (ChatBubble, String) -> Void = { _, _ in }
    /// The pointer is on the notch: a notice's countdown holds.
    var paused: Bool = false
    /// A compact card's height as its field grows with the text, so the notch can follow it.
    var onHeight: (CGFloat) -> Void = { _ in }

    @State private var reply = ""
    @FocusState private var replyFocused: Bool
    /// `@` in the follow-up field: people from your chats by name.
    @StateObject private var mentionModel = ComposerModel()
    /// What the chat field says about Nook writing a message ("@nook …").
    @State private var chatNotice: String?
    /// A chat bubble's photo shown big over the card, until it is clicked or Escape is pressed.
    @State private var zoomed: ChatBubble?
    /// The card's stage (`NotchPanelStage`): a chat's pictures open there, in the gallery.
    @Environment(\.chatMediaStage) private var mediaStage
    /// The message the chat field answers, quoted above it until it is sent or let go.
    @State private var replyingTo: ChatBubble?

    var body: some View {
        Group {
            if card.compact {
                // Only the field, level with Nook: the card asks one thing and waits for the answer. What Nook could do
                // with what is in front of you follows under it, one click each.
                // The line above it says where Nook will work and what it sees there, so what it can do is clear before
                // you type. Its spacing follows the density you chose (Settings › Appearance).
                VStack(alignment: .leading, spacing: NookTheme.Spacing.scaled(NookTheme.Spacing.md)) {
                    if let hint = card.hint { hintRow(hint) }
                    inputField
                    if !card.suggestions.isEmpty { suggestionChips }
                }
                .padding(.top, NookTheme.Spacing.scaled(NookTheme.Spacing.xs))
                .animation(NookTheme.reveal, value: card.suggestions)
                .animation(NookTheme.reveal, value: card.hint)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            } else {
                fullCard
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            if let zoomed, case .photo(let url) = zoomed.media, let image = zoomed.image ?? ChatMediaImages.image(url) {
                ImageModal(url: url, preview: image, name: zoomed.attachment ?? "",
                           onClose: { withAnimation(NookTheme.reveal) { self.zoomed = nil } },
                           onOpen: { self.zoomed = nil; onOpen(zoomed) })
                    .transition(.opacity)
            }
        }
        .onChange(of: card.id) { _, _ in zoomed = nil; chatNotice = nil; replyingTo = nil; mediaStage?.close() }
        .onExitCommand {
            // Escape first shrinks an enlarged photo back and lets go of a quoted message; only then does it close the card.
            if zoomed != nil { withAnimation(NookTheme.reveal) { zoomed = nil }; return }
            if replyingTo != nil { withAnimation(NookTheme.reveal) { replyingTo = nil }; return }
            onAction(card.escape ?? card.primary)
        }
    }

    private var fullCard: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
            header

            if case .answer(let answer) = card.detail {
                // Nook's answer as the chat shows it, scrolled when it is longer than the card.
                ScrollView(showsIndicators: false) {
                    NookAnswerView(answer: answer, onAsk: onReply)
                        .padding(.bottom, NookTheme.Spacing.xs)
                }
                .padding(.top, NookTheme.Spacing.md)
                if !answer.offers.isEmpty {
                    AnswerOfferChips(offers: answer.offers, onAsk: onReply).padding(.top, NookTheme.Spacing.md)
                }
            } else if card.input, card.title.count > 140 {
                // Long answers scroll and can be selected; they are never truncated.
                ScrollView(showsIndicators: false) {
                    titleText.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, NookTheme.Spacing.sm)
            } else {
                titleText.padding(.top, NookTheme.Spacing.sm)
            }

            detail
                .padding(.top, Self.isChat(card.detail) ? NookTheme.Spacing.md : NookTheme.Spacing.lg)

            Spacer(minLength: NookTheme.Spacing.lg)

            if !card.offers.isEmpty { offerChips.padding(.bottom, NookTheme.Spacing.md) }

            if let notice = card.notice, !notice.isEmpty {
                Text(notice)
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, NookTheme.Spacing.xs)
                    .padding(.bottom, NookTheme.Spacing.sm)
            }

            if card.input { inputField.padding(.bottom, NookTheme.Spacing.md) }

            // Buttons stay on one line each; when they do not fit side by side, they tighten up instead of wrapping.
            if card.acknowledge != nil {
                ViewThatFits(in: .horizontal) {
                    noticeRow(compact: false)
                    noticeRow(compact: true)
                }
            } else {
                actionRow
            }
        }
    }

    /// Who and where on the left, the card's state on the right: the context gives way first, so the state is always
    /// readable at a glance instead of trailing off at the end of one long line. What Nook looked at follows the
    /// context as one quiet line ("· Calendar, GitHub"), not a row of chips that competes with the status.
    private var header: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            if let agent = card.agent {
                AgentLogo(agent: agent, size: 16)
            } else if let source = card.appIcon {
                CardAppIcon(source: source)
            }
            Text(card.context)
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if !card.sources.isEmpty {
                Text("· " + card.sources.prefix(5).joined(separator: ", "))
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.textTertiary)
                    .truncationMode(.tail)
                    .nookTipWhenCut(card.sources.joined(separator: ", "))
                    .layoutPriority(-1)
            }
            Spacer(minLength: NookTheme.Spacing.md)
            if let changes = card.changes { CardLineChanges(changes: changes) }
            if let status = card.status { CardStatusPill(status: status) }
        }
    }

    /// The card's buttons, in the row every notification shares.
    private var actionRow: some View {
        let act = { (action: CardAction) -> NookNoticeAction in NookNoticeAction(action.label, symbol: action.symbol) { onAction(action) } }
        return NookNoticeActions(primary: act(card.primary),
                                 secondary: card.secondary.label.isEmpty ? nil : act(card.secondary),
                                 extra: card.extra.map(act),
                                 more: card.more.map(act),
                                 onVoice: onVoice)
    }

    /// A notice (a card with an OK): its actions in one bar, and the shared end of every notice (`NookNoticeEnd`): OK
    /// as the white main button with the countdown of the card closing by itself.
    private func noticeRow(compact: Bool) -> some View {
        let actions = ([card.primary, card.secondary] + card.extra + card.more).filter { !$0.label.isEmpty }
            .map { action in NookNoticeAction(action.label, symbol: action.symbol) { onAction(action) } }
        let acknowledge = card.acknowledge
        let ok: (() -> Void)? = acknowledge == nil ? nil : { if let acknowledge { onAction(acknowledge) } }
        return NookNoticeEnd(actions: actions, title: acknowledge?.label ?? tr("button.ok"), countdown: card.countdown,
                             paused: paused, restart: card.id, compact: compact,
                             spacing: compact ? NookTheme.Spacing.md : NookTheme.Spacing.lg, onOK: ok)
    }

    private static func isChat(_ detail: CardDetail) -> Bool {
        if case .chat = detail { return true }
        return false
    }

    /// Short sentences as the card's heading; longer answers in reading text with room between the lines, with
    /// **bold**, *italic*, and links.
    private var titleText: some View {
        let long = card.title.count > 140
        return Text(Self.rich(card.title))
            .font(long ? NookTheme.TextStyle.body : NookTheme.TextStyle.heading)
            .lineSpacing(long ? 4 : 1)
            .foregroundStyle(NookTheme.paper)
            // An agent notice keeps its title to the two lines its card is sized for; the reply is under it.
            .lineLimit(card.agent == nil ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private static func rich(_ text: String) -> AttributedString {
        MarkdownBlock.inline(MarkdownBlock.clean(text))
    }

    /// The compact card's line above its field: where Nook will work, what it sees there, and how it reaches it.
    private func hintRow(_ hint: CardHint) -> some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            Image(icon: hint.symbol)
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(NookTheme.textTertiary)
                .frame(width: 14)
            Text(hint.text)
                .font(NookTheme.TextStyle.label)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
            if let badge = hint.badge {
                Text(badge)
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.iris)
                    .lineLimit(1)
                    .padding(.horizontal, NookTheme.Spacing.sm)
                    .padding(.vertical, NookTheme.Spacing.xxs)
                    .background(NookTheme.shape(NookTheme.Radius.chip).fill(NookTheme.iris.opacity(0.12)))
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, NookTheme.Spacing.xs)
        .accessibilityElement(children: .combine)
    }

    /// A compact card's suggestions, wrapping onto a second row when they do not fit: a click sends one as typed.
    private var suggestionChips: some View {
        ChipFlow(spacing: NookTheme.Spacing.sm) {
            ForEach(card.suggestions, id: \.self) { suggestion in
                AnswerOfferChip(text: suggestion.text, symbol: suggestion.symbol) { onReply(suggestion.text) }
            }
        }
        .transition(.opacity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tr("doubletap.suggest.a11y"))
    }

    /// What Nook can do next: one click and it gets to work.
    private var offerChips: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            ForEach(card.offers, id: \.self) { offer in
                AnswerOfferChip(text: offer) { onReply(offer) }
            }
            Spacer(minLength: 0)
        }
    }

    /// The card's field: the compact card's one line, else the Chats tab's answer field, so a message card and a follow-up
    /// to Nook type the same way. A draft from the model (text put back after a failed send) fills it.
    private var inputField: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            // The answer field has its own `@` menu ("@nook"); the compact field offers people from your chats.
            if card.compact {
                // The composer shows its own `@` list above the box.
                promptField
            } else {
                chatField
            }
        }
        .onAppear {
            if let draft = card.draft { reply = draft }
        }
        // The panel can take the keyboard after the card appeared (a double tap from another app): the field asks again.
        .composerFocusOnAppear($replyFocused, enabled: card.focusesInput)
        .onChange(of: card.draft) { _, draft in
            guard let draft else { return }
            reply = draft
            replyFocused = true
        }
    }

    /// Every full card answers as the Chats tab does: Return sends, "@" opens the menu, "@nook …" lets Nook write the
    /// message into the field.
    private var chatField: some View {
        ChatReplyField(text: $reply, notice: $chatNotice, focus: $replyFocused,
                       placeholder: card.inputPrompt ?? tr("chat.followupPrompt"),
                       sendSymbol: card.replyCopiesTo == nil ? "arrow.up" : "doc.on.doc",
                       sendLabel: card.replyCopiesTo.map { tr("chats.reply.copy", $0) } ?? tr("card.send"),
                       outgoing: card.sending.map { ChatSending(text: $0) },
                       recipient: card.chatReply ? card.title : nil,
                       quote: replyingTo?.quote(contact: card.title),
                       cancelQuote: { withAnimation(NookTheme.reveal) { replyingTo = nil } },
                       draft: onDraft, send: submitReply)
            .runsActions { await AppModel.shared.runDraftActions($0) }
            .tags { card.chatReply ? AppModel.shared.chatTagPeople(card: card) : [] }
            .completes {
                if case .chat(let bubbles) = card.detail { return .chat(card.chatReply ? card.title : nil, bubbles: bubbles) }
                return ComposerCompletion.Situation(recipient: card.chatReply ? card.title : nil)
            }
            .suggestsReply(replyTurn) { await AppModel.shared.suggestCardReply(card) }
            // "@agent …" on a chat's card, as in the Chats tab: the new-session composer with the task and this chat.
            .handsToAgent(card.chatReply, lines: {
                guard case .chat(let bubbles) = card.detail else { return [] }
                return AppModel.agentLines(bubbles, contact: card.title)
            }) { instruction, lines in
                guard case .chat(let app, let name) = AppModel.cardActionPlace(card) else { return }
                AppModel.shared.handChatToAgent(app: app, chat: name, instruction: instruction, lines: lines)
            }
            .suggestsActions(actionTurn, place: AppModel.cardActionPlace(card)) { AppModel.cardActionLines(card) }
    }

    /// The newest message of the chat this card shows, when it is someone else's: the field suggests an answer to it, as the
    /// Chats tab does for the same chat.
    private var replyTurn: ChatReplySuggestion.Turn? {
        guard card.chatReply, case .chat(let bubbles) = card.detail else { return nil }
        return ChatReplySuggestion.turn(chat: AppModel.chatCardThread(card) ?? card.id, bubbles: bubbles)
    }

    /// The newest message of the chat this card shows, anyone's: Nook looks whether it can do something for it, as the
    /// Chats tab does for the same chat.
    private var actionTurn: ChatActionSuggestion.Turn? {
        guard card.chatReply, case .chat(let bubbles) = card.detail else { return nil }
        return ChatActionSuggestion.turn(chat: AppModel.chatCardThread(card) ?? card.id, bubbles: bubbles)
    }

    /// The compact card's one field (the Double Tap field): the same composer as the Nook chat, with the model and what
    /// Nook may do by itself (⇧Tab) in a tray under the box, with a cross at its right end. Return sends; Escape, the
    /// cross or a click outside the notch closes the card. A long message wraps and the box grows with it (the notch
    /// follows through `onHeight`), so all of it stays readable.
    private var promptField: some View {
        SessionComposer(text: $reply, prompt: card.inputPrompt ?? tr("chat.followupPrompt"), sendLabel: tr("card.send"),
                        focus: $replyFocused, onSend: submitReply) {
            BrainChip()
            ComposerDivider()
            NookAccessMenu(focused: replyFocused)
        }
        .rich(mentionModel, mentionConfig)
        .choicesBelowBox()
        // Closes the field as Escape does, for whoever reaches for the mouse.
        .trayTrailing {
            ToolbarIconButton("xmark", tr("button.close"), height: 20, width: 20) { onAction(card.escape ?? card.primary) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.title)
    }

    private var mentionConfig: ComposerConfig { .mentions() }

    private func submitReply() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        reply = ""
        if card.chatReply, let quoted = replyingTo {
            replyingTo = nil
            onReplyTo(text, quoted)
        } else {
            onReply(text)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch card.detail {
        case .none:
            EmptyView()
        case .event(let top, let big, let line, let subline):
            EventDetail(top: top, big: big, line: line, subline: subline)
        case .command(let command, let note):
            CommandDetail(command: command, note: note)
        case .prose(let text, let note):
            ProseDetail(text: text, note: note)
        case .action(let action, let note):
            ActionDetail(action: action, note: note)
        case .waveform:
            WaveformDetail()
        case .steps(let steps):
            StepsDetail(steps: steps)
        case .choices(let set):
            ChoicesDetail(set: set) { labels in onChoose(set.id, labels) }
                .id(set.id)   // new question, new choices
        case .diff(let title, let lines, let note):
            DiffDetail(title: title, lines: lines, note: note)
        case .facts(let facts):
            FactsDetail(facts: facts)
        case .note(let text, let label):
            NoteDetail(text: text, label: label)
        case .summary(let text):
            SummaryDetail(text: text)
        case .doubleTapRun(let run):
            DoubleTapRunDetail(run: run)
        case .answer:
            // Drawn in the title's place (`fullCard`).
            EmptyView()
        case .chat(let bubbles):
            // A message card's chat can be answered: each message can be quoted in the field, or get an emoji.
            ChatTranscript(bubbles: bubbles, contact: card.title, onOpen: onOpen,
                           onZoom: { bubble in withAnimation(NookTheme.reveal) { zoomed = bubble } },
                           onReply: quoteAction,
                           onReact: card.chatReply && card.replyCopiesTo == nil && card.chatReacts ? onReact : nil)
        }
    }

    /// Quotes a message of a message card's chat in its field; nil for any other card.
    private var quoteAction: ((ChatBubble) -> Void)? {
        guard card.chatReply, card.replyCopiesTo == nil, card.chatQuotes else { return nil }
        return { bubble in
            withAnimation(NookTheme.reveal) { replyingTo = bubble }
            replyFocused = true
        }
    }
}

// MARK: Header

/// The card's state as a tinted pill with its mark: "✓ Done" in mint, "Needs approval" in amber, "! Stuck" in coral.
private struct CardStatusPill: View {
    let status: CardStatus

    var body: some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            Image(icon: status.tone.symbol)
                .font(NookTheme.font(9.5, .bold))
            Text(status.text)
                .font(NookTheme.TextStyle.label)
                .lineLimit(1)
        }
        .foregroundStyle(status.tone.color)
        .padding(.horizontal, NookTheme.Spacing.md)
        .frame(height: 20)
        .background(NookTheme.shape(NookTheme.Radius.chip).fill(status.tone.color.opacity(0.12)))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.text)
    }
}

/// The lines an agent added and removed, in the colors a diff uses.
private struct CardLineChanges: View {
    let changes: LineChanges

    var body: some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            Text("+\(changes.added)").foregroundStyle(NookTheme.diffAdded)
            Text("−\(changes.removed)").foregroundStyle(NookTheme.diffRemoved)
        }
        .font(NookTheme.mono(11, .medium))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("card.changes", changes.added, changes.removed))
    }
}

// MARK: Detail lines

/// The real icon of the app a card comes from (WhatsApp, Mail…), before the context line; its symbol while the app is not on this Mac.
private struct CardAppIcon: View {
    let source: String
    @ObservedObject private var favicons = FaviconStore.shared

    var body: some View {
        Group {
            if let image = SourceBrand.appIcon(for: source)
                ?? SourceBrand.domain(for: source).flatMap({ favicons.image(for: $0) }) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(icon: "app.fill")
                    .font(NookTheme.TextStyle.body)
                    .foregroundStyle(NookTheme.textSecondary)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

private struct EventDetail: View {
    let top: String
    let big: String
    let line: String
    let subline: String

    var body: some View {
        // A calendar leaf (month over day) on a soft tile, then what and when.
        HStack(spacing: NookTheme.Spacing.lg) {
            VStack(spacing: 0) {
                Text(top)
                    .font(NookTheme.font(9, .semibold))
                    .foregroundStyle(NookTheme.coralSoft)
                Text(big)
                    .font(NookTheme.rounded(15, .semibold))
                    .foregroundStyle(NookTheme.paper)
            }
            .frame(width: 40, height: 40)
            .roundedBackground(NookTheme.smoke, radius: NookTheme.Radius.card)

            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                Text(line)
                    .font(NookTheme.TextStyle.strong)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(2)
                Text(subline)
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct CommandDetail: View {
    let command: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            // The whole command, never cut off: what you approve is exactly what runs. Long commands scroll. It sits in
            // a sunken well, so it reads as code apart from the words around it.
            ScrollView(.vertical) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("$ ").foregroundStyle(NookTheme.textTertiary)
                    Text(command).foregroundStyle(NookTheme.paper)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: command.count > 140 ? 120 : nil)
            .font(NookTheme.mono(13))
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.vertical, NookTheme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .roundedBackground(NookTheme.well, radius: NookTheme.Radius.card)

            Text(note)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
        }
    }
}

/// What an agent wrote for you to approve (a pull request, a brief), formatted, in the same well as a command.
private struct ProseDetail: View {
    let text: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            ScrollView(.vertical) {
                MarkdownView(text: text, size: 14)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 120)
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.vertical, NookTheme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .roundedBackground(NookTheme.well, radius: NookTheme.Radius.card)

            Text(note)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
        }
    }
}

/// A Nook action as the chat's plan step shows it: the app's icon, where it goes and the warning tag, then what it does
/// in plain text (a message exactly as it is sent, scrolled when long), and any other argument by name.
private struct ActionDetail: View {
    let action: ApprovalActionPreview
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                if action.lead != nil || !action.tag.isEmpty {
                    HStack(spacing: NookTheme.Spacing.sm) {
                        if let lead = action.lead {
                            if action.source != nil { StepSourceIcon(source: action.source, size: 12) }
                            Text(lead)
                                .font(NookTheme.TextStyle.label)
                                .foregroundStyle(NookTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: NookTheme.Spacing.sm)
                        if !action.tag.isEmpty { NookTag(action.tag, tint: action.tone.color) }
                    }
                }
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                        Text(action.body)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(NookTheme.paper)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(action.fields) { field in
                            Text(field.label + ": " + field.value)
                                .font(NookTheme.TextStyle.detail)
                                .foregroundStyle(NookTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // A short step hugs its height; only a long one scrolls.
                .frame(maxHeight: 100)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, NookTheme.Spacing.md)
            .padding(.vertical, NookTheme.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .roundedBackground(NookTheme.well, radius: NookTheme.Radius.card)

            Text(note)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
        }
    }
}

/// Your voice as it comes in: every bar is the loudness a moment ago, so new sound appears on the right and
/// scrolls left. Silence leaves the bars flat instead of showing made-up movement.
private struct WaveformDetail: View {
    private static let barWidth: CGFloat = 3
    private static let gap: CGFloat = 4
    private static let step: TimeInterval = 1.0 / 30.0

    @State private var history = VoiceHistory(count: 200)
    @ObservedObject private var energy = EnergyMonitor.shared
    @Environment(\.nookAttended) private var attended

    var body: some View {
        GeometryReader { proxy in
            // As many bars as fit: the wave runs the full width of the card.
            let count = max(1, Int((proxy.size.width + Self.gap) / (Self.barWidth + Self.gap)))
            let rate = energy.plan.progressFrameRate(attended: attended)
            // perf: the bars follow your voice as it comes in, so they are drawn each frame; only while you speak.
            TimelineView(.nookFrames(fps: rate)) { context in
                let levels = history.sample(at: context.date, step: 1.0 / max(1, rate)).suffix(count)
                HStack(spacing: Self.gap) {
                    ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                        Capsule()
                            .fill(NookTheme.mint)
                            .opacity(0.45 + 0.55 * level)
                            .frame(width: Self.barWidth, height: 4 + 24 * CGFloat(level))
                    }
                }
                .frame(width: proxy.size.width, height: 28, alignment: .trailing)
            }
            .drawingGroup()
            .frame(width: proxy.size.width, height: 28, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .accessibilityHidden(true)
    }
}

private final class VoiceHistory {
    private var levels: [Double]
    private var last = Date.distantPast

    init(count: Int) { levels = Array(repeating: 0, count: count) }

    func sample(at date: Date, step: TimeInterval) -> [Double] {
        if date.timeIntervalSince(last) >= step * 0.9 {
            last = date
            // Lift soft speech a little so quiet voices still move the bars.
            levels.removeFirst()
            levels.append(pow(VoiceLevel.shared.current, 0.7))
        }
        return levels
    }
}

private struct StepsDetail: View {
    let steps: [PlanStep]

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            ForEach(steps) { step in
                // A step is read in full before it is approved: it wraps instead of trailing off.
                HStack(alignment: .top, spacing: NookTheme.Spacing.lg) {
                    Text("\(step.number)")
                        .font(NookTheme.rounded(11, .semibold))
                        .foregroundStyle(step.tone.color)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(step.tone.color.opacity(0.14)))
                    // Where it goes, small with the app's icon, above what it does: the same step as in the chat's plan.
                    let parts = PlanReview.parts(of: step)
                    VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                        if let lead = parts.lead {
                            HStack(spacing: NookTheme.Spacing.sm) {
                                if step.source != nil { StepSourceIcon(source: step.source, size: 12) }
                                Text(lead)
                                    .font(NookTheme.TextStyle.label)
                                    .foregroundStyle(NookTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Text(parts.body)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(NookTheme.paper)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 1)
                    Spacer(minLength: NookTheme.Spacing.sm)
                    if !step.tag.isEmpty {
                        NookTag(step.tag, tint: step.tone.color)
                            .padding(.top, NookTheme.Spacing.xxs)
                    }
                }
            }
        }
    }
}

/// Options for an agent prompt. Single choice: click to answer. Multiple choices: select checkboxes and submit.
private struct ChoicesDetail: View {
    let set: ChoiceSet
    let onChoose: ([String]) -> Void
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            ForEach(set.options) { option in
                ChoiceRow(option: option, multi: set.multiSelect, checked: selected.contains(option.label)) {
                    if set.multiSelect {
                        if selected.contains(option.label) { selected.remove(option.label) } else { selected.insert(option.label) }
                    } else {
                        onChoose([option.label])
                    }
                }
                // What the option would look like, under it; shorter than in the session, the card is a glance.
                QuestionOptionPreview(text: option.preview, indent: NookTheme.Spacing.lg, lineLimit: ChoiceOption.cardPreviewLines)
            }
            if set.multiSelect {
                HStack {
                    Spacer()
                    NookPrimaryButton(title: selected.isEmpty ? tr("chat.choices.choose") : tr("chat.choices.sendCount", selected.count)) {
                        guard !selected.isEmpty else { return }
                        // Preserves the option ordering rather than the selection order.
                        onChoose(set.options.map(\.label).filter { selected.contains($0) })
                    }
                    .opacity(selected.isEmpty ? 0.5 : 1)
                }
                .padding(.top, NookTheme.Spacing.xs)
            }
        }
    }
}

private struct ChoiceRow: View {
    let option: ChoiceOption
    let multi: Bool
    let checked: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            IconDetailRow(symbol: multi ? (checked ? "checkmark.square.fill" : "square") : "arrow.right.circle",
                          tint: checked ? NookTheme.mint : (hovering ? NookTheme.paper : NookTheme.textTertiary),
                          symbolSize: 14, title: option.label, detail: option.description, detailLines: 2)
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.vertical, NookTheme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .roundedBackground(hovering || checked ? NookTheme.smoke : NookTheme.field, radius: NookTheme.Radius.card)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
    }
}

/// An edit from an agent: file name, modified lines, and a brief description.
private struct DiffDetail: View {
    let title: String
    let lines: [DiffLine]
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).foregroundStyle(NookTheme.textTertiary).padding(.bottom, NookTheme.Spacing.xs)
                    ForEach(lines) { line in
                        Text(line.text).foregroundStyle(line.color).lineLimit(1)
                    }
                }
                .font(NookTheme.mono(11.5))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.vertical, NookTheme.Spacing.md)
            .roundedBackground(NookTheme.well, radius: NookTheme.Radius.card)

            Text(note)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
        }
    }
}

/// A longer text, never cut off: it wraps, and a very long one scrolls. The label names it below.
/// What an agent said last under the card's title: quieter than the title, at most three lines, selectable.
private struct SummaryDetail: View {
    let text: String

    var body: some View {
        Text(text)
            .font(NookTheme.TextStyle.body)
            .lineSpacing(3)
            .foregroundStyle(NookTheme.textSecondary)
            .truncationMode(.tail)
            .nookTipWhenCut(text, lines: 3)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NoteDetail: View {
    let text: String
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            // A note that fits shows whole; only a long one scrolls. A bare scroll view gave way to the card's spacer
            // and collapsed to nothing, so an approval card showed its label without the step it asks about.
            ViewThatFits(in: .vertical) {
                noteText
                ScrollView(showsIndicators: false) { noteText }
            }
            .frame(maxHeight: 160)
            Text(label)
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.textTertiary)
        }
        .layoutPriority(1)
    }

    private var noteText: some View {
        Text(text)
            .font(NookTheme.TextStyle.body)
            .lineSpacing(3)
            .foregroundStyle(NookTheme.paper)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Metrics in two columns, such as the weekly summary.
private struct FactsDetail: View {
    let facts: [Fact]

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                  spacing: NookTheme.Spacing.md) {
            ForEach(facts) { fact in
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(fact.value)
                        .font(NookTheme.TextStyle.title)
                        .monospacedDigit()
                        .foregroundStyle(NookTheme.paper)
                        .lineLimit(1)
                    Text(fact.label)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                }
            }
        }
    }
}
