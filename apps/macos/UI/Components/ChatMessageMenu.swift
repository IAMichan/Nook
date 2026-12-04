import SwiftUI

/// The menu of one chat message, drawn by Nook where you right-clicked it (or under its chevron), the same for every
/// chat app: the emoji to react with in a row on top (yours marked; "+" opens every emoji in its place), then what can
/// be done with the message in groups (answer, forward and copy; change, info and the chat; delete apart, in red).
/// The entries are the message's own (`MessageMenuItems`), so it offers exactly what the chat's app lets Nook do.
struct ChatMessageMenu: View {
    /// What can be done, in order; an entry with `separated` starts a new group. Entries with a submenu are left out:
    /// the emoji row stands for React.
    let entries: [NookMenuEntry]
    /// Your emoji on the message, marked in the row; choosing it again takes it back.
    let mine: String?
    /// Nil where the chat's app takes no emoji from Nook: no row then.
    let onReact: ((String) -> Void)?
    let close: () -> Void
    /// "+" was clicked: every emoji fills the menu, without the actions under it.
    @State private var browsing = false

    private var groups: [[NookMenuEntry]] {
        var groups: [[NookMenuEntry]] = []
        for entry in entries where entry.children.isEmpty && entry.action != nil {
            if entry.separated || groups.isEmpty { groups.append([entry]) } else { groups[groups.count - 1].append(entry) }
        }
        return groups
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let onReact {
                ReactionPicker(mine: mine, onBrowse: { open in withAnimation(NookTheme.reveal) { browsing = open } }) { emoji in
                    close()
                    onReact(emoji)
                }
                if !browsing, !groups.isEmpty { divider }
            }
            if !browsing {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                        if index > 0 { divider }
                        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                            ForEach(Array(group.enumerated()), id: \.offset) { _, entry in
                                ChatMessageMenuRow(entry: entry) {
                                    close()
                                    // After the menu is gone, so an action that opens something of its own (the info,
                                    // the forward picker, a confirmation) is not shut with it.
                                    let action = entry.action
                                    DispatchQueue.main.async { action?() }
                                }
                            }
                        }
                        .padding(.horizontal, NookTheme.Spacing.xs)
                        .padding(.vertical, NookTheme.Spacing.xs)
                    }
                }
            }
        }
        .frame(minWidth: 248, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var divider: some View {
        Rectangle().fill(NookTheme.separator)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// One action in the message menu: its symbol in a fixed column, its title, and the row lit under the pointer. Delete
/// reads in red, and lights red.
private struct ChatMessageMenuRow: View {
    let entry: NookMenuEntry
    let run: () -> Void
    @State private var hovering = false

    private var tint: Color { entry.destructive ? NookTheme.coral : NookTheme.paper }

    var body: some View {
        Button(action: run) {
            HStack(spacing: NookTheme.Spacing.md) {
                Image(icon: entry.symbol ?? "circle")
                    .font(NookTheme.font(13, .medium))
                    .foregroundStyle(entry.destructive ? NookTheme.coral : (hovering ? NookTheme.paper : NookTheme.textSecondary))
                    .frame(width: 18)
                Text(entry.title)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: NookTheme.Spacing.md)
            }
            .padding(.horizontal, NookTheme.Spacing.sm)
            .padding(.vertical, NookTheme.Spacing.sm)
            .background(
                NookTheme.shape(NookTheme.Radius.control)
                    .fill(hovering ? (entry.destructive ? NookTheme.coral.opacity(0.14) : NookTheme.rowHover) : Color.clear)
            )
            .contentShape(NookTheme.shape(NookTheme.Radius.control))
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .accessibilityLabel(entry.title)
    }
}
