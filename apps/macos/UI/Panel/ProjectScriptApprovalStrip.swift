import SwiftUI

/// Commands from the repository's `nook.json` that wait for your yes before they run by themselves
/// (`ProjectScriptApprovals`): the exact commands, then Run, Skip and "Always allow for this project". Above the composer
/// of the session they belong to; `PanelApprovalBar` shows the same request in the panel's corner while that session is
/// not on screen.
struct ProjectScriptApprovalStrip: View {
    let runID: UUID
    @ObservedObject private var approvals = ProjectScriptApprovals.shared

    var body: some View {
        if let request = approvals.requests(runID: runID).first {
            ProjectScriptRequestCard(request: request)
                .padding(.horizontal, NookTheme.Spacing.lg)
                .padding(.vertical, NookTheme.Spacing.md)
                .cardBackground(NookTheme.surface, stroke: NookTheme.amber.opacity(0.35), radius: NookTheme.Radius.panel)
                .transition(.opacity.combined(with: .offset(y: -4)))
        }
    }
}

/// The content of a request: what asks, the commands in a mono well, and its `NookNoticeActions`.
struct ProjectScriptRequestCard: View {
    let request: ProjectScriptRequest

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: NookTheme.Spacing.md) {
                Image(icon: "exclamationmark.shield.fill")
                    .font(NookTheme.font(12, .semibold))
                    .foregroundStyle(NookTheme.amber)
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    Text(ProjectScriptApprovalWords.title(request))
                        .font(NookTheme.TextStyle.strong)
                        .foregroundStyle(NookTheme.paper)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(tr("ws.scriptTrust.detail"))
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ProjectScriptCommandList(scripts: request.scripts)
            ProjectScriptApprovalActions(request: request)
        }
    }
}

/// Each command as the repository wrote it, in a mono well, with its name above it when it has one of its own.
struct ProjectScriptCommandList: View {
    let scripts: [ProjectScript]

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            ForEach(scripts) { script in
                VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                    if script.name != script.command {
                        Text(script.name)
                            .font(NookTheme.TextStyle.label)
                            .foregroundStyle(NookTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Text(script.command)
                        .font(NookTheme.mono(12))
                        .foregroundStyle(NookTheme.paper.opacity(0.85))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, NookTheme.Spacing.md)
                        .padding(.vertical, NookTheme.Spacing.sm)
                        .cardBackground(NookTheme.canvas.opacity(0.6), stroke: NookTheme.line, radius: NookTheme.Radius.control)
                }
            }
        }
    }
}

/// Run (this once), Skip, and "Always allow for this project" (these exact commands).
struct ProjectScriptApprovalActions: View {
    let request: ProjectScriptRequest
    /// Rarer actions in the "…" menu (View, in the panel's corner).
    var more: [NookNoticeAction] = []

    var body: some View {
        let approvals = ProjectScriptApprovals.shared
        NookNoticeActions(
            primary: NookNoticeAction(tr("ws.scriptTrust.run")) { approvals.decide(request.id, .run) },
            secondary: NookNoticeAction(tr("ws.scriptTrust.skip")) { approvals.decide(request.id, .skip) },
            extra: [NookNoticeAction(tr("ws.scriptTrust.always")) { approvals.decide(request.id, .always) }],
            more: more
        )
    }
}

enum ProjectScriptApprovalWords {
    static func title(_ request: ProjectScriptRequest) -> String {
        let project = (request.project as NSString).lastPathComponent
        switch request.purpose {
        case .setup:
            return request.scripts.count == 1 ? tr("ws.scriptTrust.setup.one", project) : tr("ws.scriptTrust.setup.many", project, request.scripts.count)
        case .settle:
            return request.scripts.count == 1 ? tr("ws.scriptTrust.settle.one", project) : tr("ws.scriptTrust.settle.many", project, request.scripts.count)
        case .workflow:
            return request.scripts.count == 1 ? tr("ws.scriptTrust.workflow.one", project) : tr("ws.scriptTrust.workflow.many", project, request.scripts.count)
        }
    }
}
