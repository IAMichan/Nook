import SwiftUI

/// Where one item of a `SettingsListDetailCard` stands, in a word and a color: the dot and line under its name.
struct ListDetailStanding: Equatable {
    let text: String
    let color: Color
}

/// A list of things you pick one of, beside the one picked, as t3code lists its providers: one card of fixed height
/// with every item on the left (its logo, name, version, and a dot and a word on where it stands) and the item picked
/// on the right with its own scroll, under a header that repeats its logo, name and standing. Picking an item never
/// leaves the page. Settings › Coding agents and Settings › Chat apps both use it, so linking an agent and linking a
/// chat app look and work the same.
struct SettingsListDetailCard<Item: Identifiable, Logo: View, Detail: View>: View where Item.ID: Hashable {
    let title: String
    var info: String? = nil
    let items: [Item]
    /// The item shown on the right; the caller picks a default while nothing is selected.
    let picked: Item
    let select: (Item) -> Void
    let name: (Item) -> String
    let version: (Item) -> String?
    let standing: (Item) -> ListDetailStanding
    @ViewBuilder let logo: (Item, CGFloat) -> Logo
    /// The sections of the item picked, under its header.
    @ViewBuilder let detail: (Item) -> Detail

    /// The card's height: the list and the item each scroll inside it.
    private static var height: CGFloat { 540 }
    private static var listWidth: CGFloat { 250 }

    var body: some View {
        Section {
            HStack(spacing: 0) {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            listRow(item, selected: item.id == picked.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(width: Self.listWidth)
                NookDivider(vertical: true)
                Form {
                    header(picked)
                    detail(picked)
                }
                .formStyle(SettingsFormStyle())
                .font(NookTheme.TextStyle.body)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity)
                .id(picked.id)
            }
            .frame(height: Self.height)
            .roundedBackground(NookTheme.surface, radius: NookTheme.Radius.panel)
            .roundedClip(NookTheme.Radius.panel)
            .roundedStrokeBorder(NookTheme.separator, radius: NookTheme.Radius.panel)
        } header: {
            SettingsSectionTitle(title, info: info)
        }
        .settingsBareSection()
    }

    // MARK: The list

    private func listRow(_ item: Item, selected: Bool) -> some View {
        let place = standing(item)
        return Button {
            select(item)
        } label: {
            HStack(spacing: NookTheme.Spacing.md) {
                logo(item, 24)
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    HStack(spacing: NookTheme.Spacing.xs) {
                        Text(name(item))
                            .font(NookTheme.TextStyle.strong)
                            .foregroundStyle(NookTheme.paper)
                            .lineLimit(1)
                        if let version = version(item) {
                            Text(version)
                                .font(NookTheme.mono(10.5))
                                .foregroundStyle(NookTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    standingLine(place)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, NookTheme.Spacing.lg)
            .padding(.vertical, NookTheme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hoverRowFill(selected: selected, radius: nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: The item picked

    private func header(_ item: Item) -> some View {
        Section {
            HStack(spacing: NookTheme.Spacing.lg) {
                logo(item, 32)
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(name(item))
                        .font(NookTheme.TextStyle.heading)
                        .foregroundStyle(NookTheme.paper)
                    standingLine(standing(item))
                }
                Spacer(minLength: 0)
                if let version = version(item) {
                    Text(version)
                        .font(NookTheme.mono(11))
                        .foregroundStyle(NookTheme.textTertiary)
                        .textSelection(.enabled)
                }
            }
            .accessibilityElement(children: .combine)
        }
        .settingsBareSection()
    }

    private func standingLine(_ place: ListDetailStanding) -> some View {
        HStack(spacing: NookTheme.Spacing.xs) {
            Circle().fill(place.color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(place.text)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
