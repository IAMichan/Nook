import SwiftUI

/// Above a chat's answer field while it starts with "@agent" (`ChatAgentHandoff`): how far back the chat goes along to the
/// agent, how many messages that is, and what Return does (open the new-session composer, where you pick the project and
/// the agent). The same panel for every chat app, in the Chats tab and on a message card.
struct ChatAgentHandoffPanel: View {
    /// The mark of handing a chat to an agent: in the `@` menu, on the send button and here.
    static let symbol = "chevron.left.forwardslash.chevron.right"

    @Binding var scope: ChatAgentHandoff.Scope
    /// How many messages the chosen scope takes, and when the oldest of them was written.
    let count: Int
    let from: Date?
    /// What is typed after "@agent", the task the composer gets.
    let task: String
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            HStack(spacing: NookTheme.Spacing.sm) {
                Image(icon: Self.symbol)
                    .font(NookTheme.font(10.5, .semibold))
                    .foregroundStyle(NookTheme.iris)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(NookTheme.iris.opacity(0.14)))
                    .accessibilityHidden(true)
                Text(tr("chats.agent.title"))
                    .font(NookTheme.TextStyle.strong)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(1)
                Spacer(minLength: NookTheme.Spacing.sm)
                SmallPrimaryButton(title: tr("chats.agent.button"), compact: true, action: open)
                    .disabled(count == 0 && task.isEmpty)
            }
            Text(tr("chats.agent.scope.title"))
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.textTertiary)
            ChipFlow(spacing: NookTheme.Spacing.xs) {
                ForEach(ChatAgentHandoff.Scope.allCases) { option in
                    NookFilterChip(title: tr(option.titleKey), selected: option == scope) {
                        withAnimation(NookTheme.hover) { scope = option }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(tr("chats.agent.scope.title"))
            Text(summary)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(count == 0 ? NookTheme.amber : NookTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, NookTheme.Spacing.lg)
        .padding(.vertical, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground(NookTheme.composerTray, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.sheet)
        .accessibilityElement(children: .contain)
    }

    /// "42 messages, since 28 Nov at 14:02, go along. Return opens the agent composer." or that none are in reach.
    private var summary: String {
        guard count > 0 else { return tr("chats.agent.none") }
        let messages = ChatAgentHandoff.countText(count)
        let what = from.map { tr("chats.agent.since", messages, $0.formatted(date: .abbreviated, time: .shortened)) } ?? messages
        return tr("chats.agent.summary", what)
    }
}
