import SwiftUI

/// Settings › Projects: the `nook.json` commands this project may run by itself (`ProjectScriptTrust`), each with the
/// day you allowed it and a button to take it back. A command taken back asks again the next time it would run.
struct ProjectScriptTrustSection: View {
    let path: String
    @ObservedObject private var trust = ProjectScriptTrust.shared
    @State private var project = ""

    var body: some View {
        let allowed = project.isEmpty ? [] : trust.entries(project: project)
        Section {
            if allowed.isEmpty {
                ListEmptyNote(tr("settings.scriptTrust.empty"))
            } else {
                ForEach(allowed) { entry in
                    LabeledContent {
                        Button(tr("settings.scriptTrust.revoke")) { trust.revoke(entry) }
                            .controlSize(.small)
                    } label: {
                        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                            Text(entry.command)
                                .font(NookTheme.mono(12))
                                .foregroundStyle(NookTheme.paper.opacity(0.85))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(tr("settings.scriptTrust.allowedOn", entry.approvedAt.formatted(date: .abbreviated, time: .shortened)))
                                .font(NookTheme.TextStyle.caption)
                                .foregroundStyle(NookTheme.textTertiary)
                        }
                    }
                }
                if allowed.count > 1 {
                    LabeledContent {
                        Button(tr("settings.scriptTrust.revokeAll")) { trust.revokeAll(project: project) }
                            .controlSize(.small)
                    } label: {
                        SettingText("settings.scriptTrust.revokeAllRow")
                    }
                }
            }
        } header: {
            SettingsSectionTitle(tr("settings.scriptTrust.title"), info: tr("settings.scriptTrust.help"))
        }
        .task(id: path) {
            let folder = path
            project = await Task.detached(priority: .utility) { ProjectScriptTrust.projectKey(folder: folder) }.value
        }
    }
}
