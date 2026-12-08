import SwiftUI
import AppKit

/// An agent's request for a secret, drawn as the small form it is rather than as a command to allow: what the secret is
/// and why the agent wants it, a button to the page where it is found, the field with its Save button, and at the foot
/// where the value goes once given beside Deny. `ApprovalView` holds the typed value, so it is gone with the request.
struct SecretRequestForm: View {
    let secret: SecretRequestPreview
    /// The field to type the value in; nil when Nook already keeps one (or the request came without a field).
    let fieldPlaceholder: String?
    let signInURL: URL?
    /// Offer to keep the typed value in Nook's keychain (never for a sudo password).
    let keepable: Bool
    let fill: Color
    let stroke: Color
    let radius: CGFloat
    @Binding var value: String
    @Binding var remember: Bool
    let onAllow: () -> Void
    let onDeny: () -> Void
    @State private var revealed = false

    private var isEmpty: Bool { value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                Text(secret.title)
                    .font(NookTheme.TextStyle.title)
                    .foregroundStyle(NookTheme.paper)
                    .fixedSize(horizontal: false, vertical: true)
                if !secret.reason.isEmpty {
                    Text(secret.reason)
                        .font(NookTheme.TextStyle.body)
                        .foregroundStyle(NookTheme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let command = secret.command, !command.isEmpty {
                    Text(command)
                        .font(NookTheme.mono(11.5))
                        .foregroundStyle(NookTheme.paper)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, NookTheme.Spacing.md)
                        .padding(.vertical, NookTheme.Spacing.sm)
                        .cardBackground(NookTheme.field, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.control)
                        .padding(.top, NookTheme.Spacing.xs)
                }
                if secret.stored {
                    Text(tr("secrets.form.stored"))
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let signInURL { pageLink(signInURL) }

            if let fieldPlaceholder {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    HStack(spacing: NookTheme.Spacing.md) {
                        field(fieldPlaceholder)
                        SmallPrimaryButton(title: tr(keepable ? "secrets.form.save" : "button.allow"), action: onAllow)
                            .disabled(isEmpty)
                    }
                    if keepable {
                        Toggle(tr("bridge.secret.prompt.remember"), isOn: $remember)
                            .toggleStyle(.checkbox)
                            .font(NookTheme.TextStyle.caption)
                            .foregroundStyle(NookTheme.textTertiary)
                    }
                }
            }

            footer
        }
        .padding(NookTheme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground(fill, stroke: stroke, radius: radius)
    }

    /// "Open pages.infaris.com ↗" as a quiet outlined button, with the whole address under it so you see where it goes.
    private func pageLink(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            Button { NSWorkspace.shared.open(url) } label: {
                HStack(spacing: NookTheme.Spacing.sm) {
                    Text(tr("secrets.form.open", url.host ?? url.absoluteString))
                        .font(NookTheme.TextStyle.control)
                        .foregroundStyle(NookTheme.paper)
                        .lineLimit(1)
                    Image(icon: "arrow.up.right.square")
                        .font(NookTheme.font(12, .medium))
                        .foregroundStyle(NookTheme.textSecondary)
                }
                .padding(.horizontal, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
                .frame(height: 30)
                .cardBackground(NookTheme.outlineFill, stroke: NookTheme.outlineStroke, radius: NookTheme.Radius.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            .nookTip(url.absoluteString)

            Text(url.absoluteString)
                .font(NookTheme.mono(11))
                .foregroundStyle(NookTheme.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    /// The value, hidden until the eye shows it; Return saves.
    private func field(_ placeholder: String) -> some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            Group {
                if revealed {
                    TextField(text: $value, prompt: prompt(placeholder)) { EmptyView() }
                } else {
                    SecureField(text: $value, prompt: prompt(placeholder)) { EmptyView() }
                }
            }
            .textFieldStyle(.plain)
            .font(NookTheme.TextStyle.body)
            .onSubmit { if !isEmpty { onAllow() } }

            Button { revealed.toggle() } label: {
                Image(icon: revealed ? "eye.slash" : "eye")
                    .font(NookTheme.font(12, .medium))
                    .foregroundStyle(NookTheme.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            .nookTip(tr(revealed ? "secrets.form.hide" : "secrets.form.show"))
            .accessibilityLabel(tr(revealed ? "secrets.form.hide" : "secrets.form.show"))
        }
        .padding(.leading, NookTheme.Spacing.md + NookTheme.Spacing.xxs)
        .padding(.trailing, NookTheme.Spacing.sm)
        .frame(minWidth: 160, maxWidth: .infinity)
        .frame(height: 30)
        .cardBackground(NookTheme.field, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.control)
    }

    /// The placeholder, quiet, so it does not read as a value already typed.
    private func prompt(_ text: String) -> Text {
        Text(text).foregroundColor(NookTheme.textTertiary)
    }

    /// Where the value goes once given, and Deny; without a field, Allow beside it.
    private var footer: some View {
        HStack(alignment: .center, spacing: NookTheme.Spacing.md) {
            Label {
                Text(secret.promise).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(icon: secret.warning ? "exclamationmark.triangle" : "checkmark.shield")
            }
            .font(NookTheme.TextStyle.detail)
            .foregroundStyle(secret.warning ? NookTheme.coralSoft : NookTheme.textTertiary)
            Spacer(minLength: NookTheme.Spacing.sm)
            NookGhostButton(title: tr("button.deny"), compact: true, height: 24, action: onDeny)
            if fieldPlaceholder == nil {
                SmallPrimaryButton(title: tr("button.allow"), compact: true, action: onAllow)
            }
        }
    }
}
