import SwiftUI

/// Settings › Automation › Webhooks: services of yours that hear when a session finishes, fails or needs you, or a watched
/// pull request changes (`NookEvents`). Each hook has an address, the events it wants and a secret in the Keychain that
/// signs every delivery; its log shows the last tries. Nothing polls: the rows read the center when they appear.
struct OutgoingWebhooksSection: View {
    @ObservedObject private var center = NookEventCenter.shared
    @State private var name = ""
    @State private var url = ""
    @State private var secret = ""
    @State private var events: Set<NookEventKind> = [.sessionFinished, .sessionNeedsAttention]
    @State private var adding = false

    var body: some View {
        Section {
            ForEach(center.hooks) { hook in OutgoingWebhookRow(hook: hook) }
            if center.hooks.isEmpty, !adding { SettingNote(tr("webhooks.none"), tone: .info) }
            if adding { form } else {
                LabeledContent {
                    Button(tr("webhooks.add")) {
                        secret = Self.newSecret()
                        adding = true
                    }
                    .controlSize(.small)
                } label: {
                    SettingLabel(tr("webhooks.add"), detail: tr("webhooks.add.detail"))
                }
            }
        } header: {
            SettingsSectionTitle(tr("webhooks.title"), info: tr("webhooks.footer"))
        }
    }

    @ViewBuilder private var form: some View {
        SettingFieldRow(tr("webhooks.name")) {
            TextField(tr("webhooks.name"), text: $name, prompt: Text(tr("webhooks.name.placeholder")).foregroundStyle(NookTheme.textTertiary))
        }
        SettingFieldRow(tr("webhooks.url"), detail: tr("webhooks.url.detail")) {
            TextField(tr("webhooks.url"), text: $url, prompt: Text(verbatim: "https://").foregroundStyle(NookTheme.textTertiary))
        }
        SettingFieldRow(tr("webhooks.secret"), detail: tr("webhooks.secret.detail")) {
            SecureField(tr("webhooks.secret"), text: $secret)
        }
        ForEach(NookEventKind.allCases) { kind in
            Toggle(isOn: Binding(get: { events.contains(kind) },
                                 set: { if $0 { events.insert(kind) } else { events.remove(kind) } })) {
                SettingLabel(tr("webhooks.event." + kind.rawValue), detail: kind.rawValue)
            }
        }
        if !url.isEmpty, !OutgoingWebhook.isValidURL(url) { SettingNote(tr("webhooks.url.invalid"), tone: .warning) }
        HStack(spacing: NookTheme.Spacing.sm) {
            Spacer()
            Button(tr("button.cancel")) { reset() }.controlSize(.small)
            Button(tr("webhooks.save")) {
                if center.add(name: name, url: url, events: NookEventKind.allCases.filter(events.contains), secret: secret) != nil { reset() }
            }
            .controlSize(.small)
            .keyboardShortcut(.defaultAction)
            .disabled(!OutgoingWebhook.isValidURL(url) || events.isEmpty)
        }
    }

    private func reset() {
        adding = false
        name = ""
        url = ""
        secret = ""
        events = [.sessionFinished, .sessionNeedsAttention]
    }

    /// A random secret to start with, 32 bytes as hex: you copy it into the service that receives the hook.
    static func newSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        return WebhookHex.encode(Data(bytes))
    }
}

/// One hook: its name and address, on or off, a test, the events it wants, its secret and its last deliveries.
private struct OutgoingWebhookRow: View {
    let hook: OutgoingWebhook
    @ObservedObject private var center = NookEventCenter.shared
    @StateObject private var copied = CopiedMoment()

    var body: some View {
        let records = center.deliveries.records(for: hook.id)
        SettingsFold(hook.name, summary: summary(records.first)) {
            Toggle(isOn: Binding(get: { hook.enabled }, set: { on in var next = hook; next.enabled = on; center.update(next) })) {
                SettingLabel(tr("webhooks.enabled"), detail: hook.url)
            }
            ForEach(NookEventKind.allCases) { kind in
                Toggle(isOn: Binding(get: { hook.events.contains(kind) }, set: { on in
                    var next = hook
                    next.events = NookEventKind.allCases.filter { $0 == kind ? on : hook.events.contains($0) }
                    if !next.events.isEmpty { center.update(next) }
                })) {
                    SettingLabel(tr("webhooks.event." + kind.rawValue), detail: kind.rawValue)
                }
            }
            LabeledContent {
                HStack(spacing: NookTheme.Spacing.xs) {
                    Button(copied.copied ? tr("button.copied") : tr("webhooks.secret.new")) {
                        let secret = OutgoingWebhooksSection.newSecret()
                        center.setSecret(secret, for: hook.id)
                        copied.copy(secret)
                    }
                    .controlSize(.small)
                }
            } label: {
                SettingLabel(tr("webhooks.secret"), detail: tr(center.hasSecret(hook.id) ? "webhooks.secret.set" : "webhooks.secret.missing"))
            }
            HStack(spacing: NookTheme.Spacing.sm) {
                Button(tr("webhooks.test")) { center.sendTest(hook.id) }.controlSize(.small)
                Spacer()
                ConfirmedButton(tr("webhooks.remove"), question: tr("webhooks.remove.confirm", hook.name)) { center.remove(hook.id) }
                    .controlSize(.small)
            }
            if records.isEmpty {
                SettingNote(tr("webhooks.log.empty"), tone: .info)
            } else {
                ForEach(records.prefix(10)) { record in
                    SettingNote(line(record), tone: record.delivered ? .success : (record.retryAt == nil ? .error : .warning))
                }
            }
        }
    }

    private func summary(_ last: OutgoingDeliveryRecord?) -> String {
        guard hook.enabled else { return tr("webhooks.off") }
        guard let last else { return tr("webhooks.events", hook.events.count) }
        return last.delivered ? tr("webhooks.lastDelivered", last.at.formatted(date: .omitted, time: .shortened))
            : tr("webhooks.lastFailed", last.at.formatted(date: .omitted, time: .shortened))
    }

    private func line(_ record: OutgoingDeliveryRecord) -> String {
        let time = record.at.formatted(date: .abbreviated, time: .shortened)
        let outcome = record.delivered ? tr("webhooks.log.delivered", record.status ?? 200)
            : record.error ?? tr("webhooks.log.failed")
        let retry = record.retryAt.map { tr("webhooks.log.retry", $0.formatted(date: .omitted, time: .shortened)) } ?? ""
        return [time, record.kind.rawValue, tr("webhooks.log.attempt", record.attempt), outcome, retry]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
