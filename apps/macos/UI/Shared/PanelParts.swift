import SwiftUI

// The small parts every list and page repeats, in both apps (apps/ios/project.yml compiles this file too): a count, a
// group's name, a filter chip, the lines between rows, the quiet card that groups rows, an empty panel, and a status
// as a mark and a word. Never rebuild one of these inline.

/// How many things wait for you: a small amber count (a tab, a list's title). Zero shows nothing.
struct NookCountBadge: View {
    let count: Int
    /// A solid amber pill with dark numerals, for a list where unread has to stand out at a glance (a chat app's list,
    /// as WhatsApp marks it). Elsewhere the faint wash: it tells without shouting.
    var prominent = false
    /// A muted chat's count: grey, so it is seen but does not call (`prominent` only).
    var quiet = false

    private var fill: Color { quiet ? NookTheme.textTertiary : NookTheme.amber }

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(NookTheme.textFont(prominent ? 11 : 10, prominent ? .bold : .semibold, design: .rounded))
                .foregroundStyle(prominent ? NookTheme.ink : NookTheme.amber)
                .padding(.horizontal, prominent ? NookTheme.Spacing.sm - 1 : NookTheme.Spacing.xs)
                .frame(minWidth: prominent ? 20 : 16, minHeight: prominent ? 20 : 16)
                .background(prominent
                            ? AnyShapeStyle(fill)
                            : AnyShapeStyle(NookTheme.amber.opacity(0.14)),
                            in: Capsule())
        }
    }
}

/// A group's name inside a list or a page ("Pinned", "For you"): small, quiet, never uppercase.
struct NookSectionLabel: View {
    let title: String
    /// Lines the label up with the text of the rows under it: a list's rows by default, a page's own edge with less.
    var inset: CGFloat = NookTheme.Spacing.lg

    init(_ title: String, inset: CGFloat = NookTheme.Spacing.lg) {
        self.title = title
        self.inset = inset
    }

    var body: some View {
        Text(title)
            .font(NookTheme.TextStyle.label)
            .foregroundStyle(NookTheme.textTertiary)
            .lineLimit(1)
            .padding(.horizontal, inset)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A filter chip in a row of them ("All", "Sessions 4"): a quiet capsule, filled with the accent when chosen, with an
/// optional count after the title.
struct NookFilterChip: View {
    let title: String
    var count: Int? = nil
    let selected: Bool
    /// The state of what the chip stands for (a workflow's newest run), shown only while it runs or when it failed; on
    /// the Mac from `init(title:count:selected:mark:action:)`.
    var mark: AnyView? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.xs) {
                if let mark { mark }
                Text(title).font(NookTheme.TextStyle.label)
                if let count {
                    Text("\(count)").font(NookTheme.textFont(11, .medium, design: .rounded)).opacity(0.7)
                }
            }
            .foregroundStyle(selected ? NookTheme.onIris : (hovering ? NookTheme.paper : NookTheme.textStrong))
            .padding(.horizontal, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
            .padding(.vertical, SharedMetrics.isPhone ? 0 : NookTheme.Spacing.xs + 1)
            .frame(minHeight: SharedMetrics.isPhone ? SharedMetrics.chipHeight : nil)
            .background(NookTheme.shape(NookTheme.Radius.control).fill(selected ? NookTheme.iris : NookTheme.smoke))
            .contentShape(NookTheme.shape(NookTheme.Radius.control))
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The one hairline between rows or regions. `inset` leaves room on the leading side (under a row's icon).
struct NookDivider: View {
    var vertical = false
    var inset: CGFloat = 0
    /// A line that marks something (where the new messages start) takes that state's color.
    var tint: Color = NookTheme.border

    var body: some View {
        if vertical {
            Rectangle().fill(tint).frame(width: 1)
        } else {
            Rectangle().fill(tint).frame(height: 1).padding(.leading, inset)
        }
    }
}

/// The line between two items of a list (a chat in the Chats tab): clearer than a `NookDivider`, inset
/// to the rows' text, with a little room above and below. Put it before every item but the first.
struct NookRowSeparator: View {
    var body: some View {
        Rectangle().fill(NookTheme.separator)
            .frame(height: 1)
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.vertical, NookTheme.Spacing.xxs)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The quiet card that groups rows (home's "For you", a list of results): the field fill, the panel's corners, no
    /// stroke. Rows inside are split with `NookDivider`.
    func panelCard() -> some View {
        background(NookTheme.field)
            .roundedClip(NookTheme.Radius.panel)
    }
}

/// What something says beside its buttons (a confirmation, a recovery card, a banner): the buttons on the right while
/// the text keeps a readable width (`readable`) beside them, and on a line of their own under it in a narrow tab, instead
/// of the text squeezed to a word per line next to buttons that never shrink.
struct AdaptiveActionRow<Message: View, Actions: View>: View {
    var spacing: CGFloat = NookTheme.Spacing.md
    var alignment: VerticalAlignment = .center
    /// The narrowest the message may get before the buttons move under it.
    var readable: CGFloat = 180
    @ViewBuilder let message: () -> Message
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: alignment, spacing: spacing) {
                message().frame(minWidth: 0, idealWidth: readable, maxWidth: .infinity, alignment: .leading)
                HStack(spacing: NookTheme.Spacing.sm) { actions() }.fixedSize()
            }
            VStack(alignment: .leading, spacing: spacing) {
                message().frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: NookTheme.Spacing.sm) {
                    Spacer(minLength: 0)
                    actions()
                }
            }
        }
    }
}

/// A whole panel or screen without content (empty, loading, or unavailable): its symbol (a small spinner in its place
/// while `loading`), what it means, and a clear call to action: one main `action`, or the buttons of `actions` in a row.
struct WSEmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    var message: String?
    var loading = false
    var action: (title: String, run: () -> Void)?
    @ViewBuilder var actions: () -> Actions

    init(symbol: String, title: String, message: String? = nil, loading: Bool = false,
         action: (title: String, run: () -> Void)? = nil, @ViewBuilder actions: @escaping () -> Actions) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.loading = loading
        self.action = action
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 10) {
            if loading {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: 26)
            } else {
                symbolView
                    .font(NookTheme.font(26, .light))
                    .foregroundStyle(NookTheme.textTertiary)
            }
            Text(title)
                .font(NookTheme.TextStyle.title)
                .foregroundStyle(NookTheme.paper)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(NookTheme.TextStyle.body)
                    .foregroundStyle(NookTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let action {
                NookPrimaryButton(title: action.title, action: action.run)
                    .padding(.top, NookTheme.Spacing.xs)
            }
            if Actions.self != EmptyView.self {
                HStack(spacing: NookTheme.Spacing.sm) { actions() }
                    .padding(.top, NookTheme.Spacing.xs)
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// On the Mac through `NookSymbol`, so a pull request's own mark (`PullRequestIcon.generic`) draws too.
    @ViewBuilder private var symbolView: some View {
        #if os(macOS)
        NookSymbol(symbol, size: 26)
        #else
        Image(icon: symbol)
        #endif
    }
}

extension WSEmptyState where Actions == EmptyView {
    init(symbol: String, title: String, message: String? = nil, loading: Bool = false,
         action: (title: String, run: () -> Void)? = nil) {
        self.init(symbol: symbol, title: title, message: message, loading: loading, action: action) { EmptyView() }
    }
}

/// The ground every small badge in a row stands on (status, pull request): no fill and no edge, so a row shows
/// a status as a mark and a word only, 18pt high so it fits a 12pt text line without making the row taller.
struct RowBadgeBackground: ViewModifier {
    var horizontal: CGFloat = NookTheme.Spacing.xs

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, horizontal)
            // 18 pt on the Mac; at least that on the phone, where the text follows Dynamic Type.
            .frame(minHeight: 18, maxHeight: SharedMetrics.isPhone ? nil : 18)
            .fixedSize()
    }
}

/// A status as a mark and a word in a row's meta line (`AgentStatusBadge` on the Mac, `StatusPill` on the phone): the
/// mark and the word both wear the state's color, without a fill, so a status reads at a glance and a list of them stays
/// free of blocks. `detail` ("3m", "until 9:00") follows the word.
struct StatusBadgeLabel<Mark: View>: View {
    let word: String
    var detail: String? = nil
    let tint: Color
    /// Only the mark, for a row too narrow for the word.
    var markOnly = false
    @ViewBuilder var mark: () -> Mark

    var body: some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            mark()
                .font(NookTheme.textFont(9.5, .semibold))
                .frame(width: SharedMetrics.isPhone ? 12 : 10, height: SharedMetrics.isPhone ? 12 : 10)
            if !markOnly {
                Text(word)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(tint)
                    .lineLimit(1)
            }
            if let detail, !markOnly {
                Text(detail)
                    .font(NookTheme.TextStyle.label.monospacedDigit())
                    .foregroundStyle(tint)
                    .lineLimit(1)
            }
        }
        .modifier(RowBadgeBackground())
    }
}

/// The header of a shelf of rows that folds: its name on the left, its count and a chevron on the right. `accessory`
/// sits before the count.
struct NookShelfHeader<Accessory: View>: View {
    let title: String
    var count: Int? = nil
    let open: Bool
    let action: () -> Void
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.md) {
                Text(title)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.textSecondary)
                Spacer(minLength: 0)
                accessory()
                if let count {
                    Text("\(count)")
                        .font(NookTheme.TextStyle.detail.monospacedDigit())
                        .foregroundStyle(NookTheme.textTertiary)
                }
                Image(icon: "chevron.down")
                    .font(NookTheme.textFont(10, .semibold))
                    .rotationEffect(.degrees(open ? 0 : -90))
                    .foregroundStyle(NookTheme.textTertiary)
                    .frame(width: 12)
            }
            .padding(.horizontal, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
            .frame(minHeight: SharedMetrics.isPhone ? 36 : 32, maxHeight: SharedMetrics.isPhone ? nil : 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(open ? sharedText("compose.queue.expanded", "expanded") : "")
    }
}

extension NookShelfHeader where Accessory == EmptyView {
    init(title: String, count: Int? = nil, open: Bool, action: @escaping () -> Void) {
        self.init(title: title, count: count, open: open, action: action) { EmptyView() }
    }
}

/// A small pill between two hairlines across the conversation, in the place of a line of the timeline: "Stopped at
/// 20:10", a usage limit, an approval's request. Its words and compact buttons go in `content`; the pill keeps its own
/// width (`fixed`) or gives way to the hairlines first and then cuts its words short.
struct HairlineMarker<Content: View>: View {
    /// The pill at its own width. Off when the words inside choose a shorter form or cut themselves short.
    var fixed = true
    /// The room after the last item: small beside a compact button, the same as the leading room beside words.
    var trailing: CGFloat = NookTheme.Spacing.xs
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: NookTheme.Spacing.md) {
            NookDivider()
            pill
            NookDivider()
        }
    }

    @ViewBuilder
    private var pill: some View {
        let shaped = HStack(spacing: NookTheme.Spacing.sm) { content }
            .padding(.leading, NookTheme.Spacing.lg)
            .padding(.trailing, trailing)
            .padding(.vertical, NookTheme.Spacing.xs)
            .cardBackground(NookTheme.well, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.card)
        if fixed { shaped.fixedSize() } else { shaped.layoutPriority(1) }
    }
}
