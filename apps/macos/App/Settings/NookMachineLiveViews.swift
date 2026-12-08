import SwiftUI

extension NookMachineLiveText {
    static func status(_ state: NookMachineLinkState) -> ServiceStatus {
        switch state.phase {
        case .connected: return .connected
        case .connecting, .reconnecting: return .connecting
        case .offline: return .unreachable
        }
    }
}

/// The opened part of a Nook computer's row: why it cannot be reached and what to do, or what runs there now.
struct NookMachineLiveDetails: View {
    let name: String
    let state: NookMachineLinkState
    let retry: () -> Void

    var body: some View {
        switch state.phase {
        case .offline:
            if let diagnosis = state.diagnosis {
                SettingNote(NookMachineLiveText.headline(diagnosis.cause, name: name), tone: .warning)
                let steps = diagnosis.steps.compactMap { NookMachineLiveText.step($0, name: name) }
                if !steps.isEmpty { SettingNote(steps.map { "• " + $0 }.joined(separator: "\n")) }
            } else {
                SettingNote(tr("nookMachine.live.checking"))
            }
            HStack(spacing: NookTheme.Spacing.md) {
                Button(tr("nookMachine.live.retry"), action: retry)
                if let next = state.nextAttempt, next > Date() {
                    SettingNote(tr("nookMachine.live.nextAttempt", next.formatted(.relative(presentation: .named))))
                }
            }
        case .connected:
            SettingNote(NookMachineLiveText.sessions(state.sessions), tone: .success)
        case .connecting, .reconnecting:
            EmptyView()
        }
        if let last = state.lastConnected, !state.isConnected {
            LabeledContent(tr("nookMachine.live.lastConnected")) {
                Text(last.formatted(.relative(presentation: .named))).foregroundStyle(NookTheme.textSecondary)
            }
        }
    }
}
