import SwiftUI

/// Settings › Privacy: the action log. What Nook carried out for you, when, and with what result.
struct AuditLogSection: View {
    @EnvironmentObject private var app: AppModel
    @State private var query = ""
    @State private var entries: [AuditEntry] = []
    @State private var note = ""

    var body: some View {
        Section {
            NookSearchField(prompt: tr("privacy.log.search"), text: $query, style: .inline, onSubmit: load)
                // Once you pause typing: the search reads up to 90 days of the log, and ran with every key.
                .task(id: query) {
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled { load() }
                }
            if entries.isEmpty {
                ListEmptyNote(tr("privacy.log.empty"))
            }
            // Grouped by day, one line per action: what ran, what came of it, and the time. The arguments and the whole
            // result show under the pointer, so a hundred actions read as a list instead of a wall of JSON.
            let shown = Array(entries.prefix(100))
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                if index == 0 || !Calendar.current.isDate(entry.date, inSameDayAs: shown[index - 1].date) {
                    NookSectionLabel(ChatTimeline.dayLabel(entry.date, locale: Locale(identifier: NookDates.appLocale)),
                                     inset: 0)
                }
                AuditLogRow(entry: entry)
            }
            HStack {
                Spacer()
                if !note.isEmpty { SettingNote(note) }
                ConfirmedButton(tr("privacy.log.clear"), question: tr("confirm.clearAudit"), detail: tr("confirm.clearAudit.detail")) {
                    app.store.clearAudit()
                    note = tr("privacy.log.cleared")
                    load()
                }
                .disabled(entries.isEmpty)
            }
        } header: {
            SettingsSectionTitle(tr("privacy.log.title"), info: tr("privacy.log.footer"))
        }
        .onAppear(perform: load)
    }

    private func load() {
        entries = app.store.auditEntries(limit: 200, matching: query)
    }
}

/// One action in the log on one line: a mark for how it ended, the tool, what came of it, and the time.
private struct AuditLogRow: View {
    let entry: AuditEntry

    /// Nook's own actions write "FOUT: …", an agent's tool use through the bridge "mislukt" or "mislukt: …".
    private var failed: Bool { entry.result.hasPrefix("FOUT") || entry.result.hasPrefix("mislukt") }

    /// The whole result and the arguments, for the tooltip.
    private var details: String {
        let args = entry.args == "{}" ? "" : entry.args
        return [entry.result, args].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: NookTheme.Spacing.sm) {
            Image(icon: failed ? "xmark.circle.fill" : "checkmark.circle")
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(failed ? NookTheme.coral : NookTheme.textTertiary)
                .accessibilityLabel(tr("privacy.log.failed"))
                .accessibilityHidden(!failed)
            Text(entry.tool)
                .font(NookTheme.mono(12, .medium))
                .foregroundStyle(NookTheme.paper)
                .lineLimit(1)
                .layoutPriority(1)
            Text(entry.result.replacingOccurrences(of: "\n", with: " "))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(failed ? NookTheme.coral : NookTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: NookTheme.Spacing.md)
            Text(NookDates.clock(entry.date))
                .font(NookTheme.TextStyle.detail)
                .monospacedDigit()
                .foregroundStyle(NookTheme.textTertiary)
        }
        .contentShape(Rectangle())
        .nookTip(details)
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }
}
