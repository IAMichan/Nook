import SwiftUI
import AppKit

/// Settings › Pull requests › Issues: where the Issues page reads from and whether a newly assigned issue raises a
/// notice. GitHub, GitLab and Gitea come with the accounts and code hosts above; Linear and Jira are added here with a
/// token of their own, kept in the Keychain (`IssueTrackerCredentials`).
struct IssueSettingsSection: View {
    @AppStorage(IssueStore.notifyKey) private var notify = true
    @State private var linear = IssueTrackerCredentials.isConfigured(.linear)
    @State private var jira = IssueTrackerCredentials.jira?.site
    @State private var adding: IssueSource?

    var body: some View {
        Section {
            SettingToggle(tr("issues.settings.notify"), detail: tr("issues.settings.notifyDetail"), isOn: $notify)
            SettingNote(tr("issues.settings.forges"))
            trackerRow(.linear, connected: linear, detail: nil)
            trackerRow(.jira, connected: jira != nil, detail: jira)
        } header: {
            ConnectionListHeader(title: tr("issues.settings.title"), info: tr("issues.settings.info"))
                .sheet(item: $adding, onDismiss: reload) { source in
                    IssueTrackerSetupSheet(source: source)
                }
        }
        .onAppear(perform: reload)
    }

    @ViewBuilder
    private func trackerRow(_ source: IssueSource, connected: Bool, detail: String?) -> some View {
        if connected {
            ConnectionRow(
                title: source.name,
                status: .connected,
                statusText: tr("codeHost.tokenSaved"),
                detail: detail,
                removal: ConnectionRemoval(title: tr("settings.forge.remove"), question: tr("issues.settings.removeQuestion", source.name),
                                           detail: tr("issues.settings.removeDetail", source.name)) {
                    IssueTrackerCredentials.remove(source)
                    ToastCenter.shared.success(tr("connection.removed", source.name))
                    reload()
                    Task { await IssueStore.shared.refresh(force: true, quiet: true) }
                }
            ) {
                ServiceTile(domain: source.domain, fallback: "smallcircle.filled.circle")
            } menu: {
                Button(tr("issues.settings.replaceToken")) { adding = source }
            }
        } else {
            LabeledContent {
                Button(tr("issues.settings.connect")) { adding = source }
            } label: {
                HStack(spacing: NookTheme.Spacing.md) {
                    ServiceTile(domain: source.domain, fallback: "smallcircle.filled.circle")
                    SettingLabel(source.name, hint: tr("issues.settings.detail." + source.rawValue))
                }
            }
        }
    }

    private func reload() {
        linear = IssueTrackerCredentials.isConfigured(.linear)
        jira = IssueTrackerCredentials.jira?.site
    }
}

/// Adding Linear's API key, or Jira's site, email and API token, in the numbered steps of every setup: make the token,
/// paste it, and Nook saves it in the Keychain and reads the issues with it.
struct IssueTrackerSetupSheet: View {
    let source: IssueSource
    @Environment(\.dismiss) private var dismiss
    @State private var site = ""
    @State private var email = ""
    @State private var token = ""
    @State private var failed = false

    private var canSave: Bool {
        let hasToken = !ConnectorField.clean(token).isEmpty
        switch source {
        case .jira: return hasToken && JiraIssues.normalizeSite(site) != nil && email.contains("@")
        default: return hasToken
        }
    }

    private var tokenPage: URL? {
        switch source {
        case .linear: return URL(string: "https://linear.app/settings/account/security")
        case .jira: return URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")
        case .github, .gitlab, .gitea: return nil
        }
    }

    var body: some View {
        SetupSheet(title: tr("issues.settings.addTitle", source.name), subtitle: tr("issues.settings.detail." + source.rawValue), width: 480) {
            ServiceTile(domain: source.domain, fallback: "smallcircle.filled.circle", size: 48)
        } content: {
            SetupStep(number: 1, title: tr("issues.settings.step.token." + source.rawValue)) {
                if let tokenPage {
                    Button(tr("issues.settings.openTokenPage")) { NSWorkspace.shared.open(tokenPage) }
                }
            }
            SetupStep(number: 2, title: tr("issues.settings.step.paste"), done: canSave) {
                if source == .jira {
                    TextField(tr("issues.settings.site"), text: $site, prompt: Text("acme.atlassian.net").foregroundStyle(NookTheme.textTertiary))
                        .settingsField()
                    TextField(tr("issues.settings.email"), text: $email, prompt: Text("you@example.com").foregroundStyle(NookTheme.textTertiary))
                        .settingsField()
                }
                SecureField(tr("issues.settings.token"), text: $token, prompt: Text(source == .linear ? "lin_api_…" : "token").foregroundStyle(NookTheme.textTertiary))
                    .settingsField()
                    .onSubmit(save)
                if failed { SettingNote(tr("issues.settings.saveFailed"), tone: .warning) }
            }
        } footer: {
            Spacer()
            Button(tr("button.cancel")) { dismiss() }
                .sheetCancelButton()
            Button(tr("button.save"), action: save)
                .sheetPrimaryButton()
                .disabled(!canSave)
        }
    }

    private func save() {
        guard canSave else { return }
        let saved: Bool
        switch source {
        case .linear: saved = IssueTrackerCredentials.saveLinear(token)
        case .jira: saved = IssueTrackerCredentials.saveJira(site: site, email: email, token: token)
        case .github, .gitlab, .gitea: saved = false
        }
        guard saved else {
            failed = true
            return
        }
        token = ""
        ToastCenter.shared.success(tr("connection.added", source.name))
        Task { await IssueStore.shared.refresh(force: true, quiet: true) }
        dismiss()
    }
}
