import SwiftUI

/// Settings › Privacy: which sources only a brain on this Mac may read.
extension SettingsView {
    // MARK: Only on this Mac

    /// A tab of its own: what is kept on this Mac and the two quick choices first, then a chip per source, which grows
    /// with every service you link, so it can be searched.
    @ViewBuilder
    var privateSourcesSection: some View {
        Section {
            SettingNote(settings.isLocalBrain
                        ? tr("settings.private.activeLocal")
                        : tr("settings.private.activeExternal", settings.privateSources.count))
            HStack {
                Button(tr("settings.private.all")) { settings.localOnlySources = SourceCatalog.personal }
                Button(tr("settings.private.none")) { settings.localOnlySources = [] }
                    .disabled(settings.localOnlySources.isEmpty)
                Spacer()
            }
        } header: {
            SettingsSectionTitle(tr("settings.private.title"), info: tr("settings.private.footer"))
        }
        Section {
            NookSearchField(prompt: tr("settings.private.search"), text: $sourceQuery, style: .inline)
            let text = sourceQuery.trimmingCharacters(in: .whitespaces)
            let shown = SourceCatalog.all.filter { text.isEmpty || Self.sourceName($0).localizedCaseInsensitiveContains(text) }
            // One chip per source, wrapping over the width: thirty sources read at a glance, and the ones kept on this
            // Mac stand out filled with a closed lock, instead of a column of thirty switches.
            ChipFlow(spacing: NookTheme.Spacing.sm) {
                ForEach(shown, id: \.id) { source in
                    // The privacy level can keep a source on this Mac by itself (the screen when strict), and the
                    // browser page goes with the screen: shown kept and locked.
                    let byLevel = settings.keptByRule(source.id)
                    let kept = byLevel || settings.localOnlySources.contains(source.id)
                    NookFilterChip(title: Self.sourceName(source), selected: kept,
                                   mark: AnyView(Image(icon: kept ? "lock.fill" : "lock.open")
                                       .font(NookTheme.TextStyle.caption))) {
                        localOnlyBinding(source.id).wrappedValue.toggle()
                    }
                    .disabled(byLevel)
                    .accessibilityAddTraits(.isToggle)
                    .nookTip(byLevel ? tr(settings.privacyLevel.localOnlySources.contains(source.id) ? "settings.private.byLevel" : "settings.private.withScreen") : "")
                }
            }
            .padding(.vertical, NookTheme.Spacing.xs)
            if shown.isEmpty { SettingNote(tr("settings.search.none")) }
        } header: {
            Text(tr("settings.private.choose", settings.localOnlySources.count, SourceCatalog.all.count))
        }
    }

    /// A source by its name in the app's language: the catalogue's own titles are the words Nook matches questions on
    /// (Dutch for the Mac's own sources), not what Settings should show.
    static func sourceName(_ source: SourceDescriptor) -> String {
        let key = "source.name.\(source.id)"
        let name = tr(key)
        return name == key ? source.title : name
    }

    private func localOnlyBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { settings.localOnlySources.contains(id) },
            set: { on in
                if on { settings.localOnlySources.insert(id) } else { settings.localOnlySources.remove(id) }
            }
        )
    }
}
