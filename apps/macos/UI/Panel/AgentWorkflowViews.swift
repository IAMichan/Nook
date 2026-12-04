import SwiftUI

/// Workflows in the Agents tab, above the session list: each run that is active or ended today, with how far it got.
/// Opened, a run lists its steps (done, at work, waiting on you, failed), each step's result, the sessions it started
/// (a click opens one), its question with the answers to pick, and Stop or Remove. The panel's corner shows the same
/// question while the list is not on screen (`PanelApprovalBar`).
struct AgentWorkflowRunsStrip: View {
    /// Opens a session by its Agents list id ("run:<uuid>").
    let open: (String) -> Void
    @ObservedObject private var runner = AgentWorkflowRunner.shared

    /// Ended runs stay in sight this long; the rest are in Settings › Automation › Workflows.
    private static let recent: TimeInterval = 12 * 3600

    var body: some View {
        let shown = runner.runs.filter { $0.status.isActive || Date().timeIntervalSince($0.updatedAt) < Self.recent }
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
                Text(tr("workflow.strip.title"))
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.textTertiary)
                    .padding(.horizontal, NookTheme.Spacing.sm)
                ForEach(shown.prefix(4)) { run in
                    AgentWorkflowRunCard(run: run, open: open)
                }
            }
        }
    }
}

/// One run: its name, state and progress; opened, its steps.
struct AgentWorkflowRunCard: View {
    let run: AgentWorkflowRun
    let open: (String) -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            Button {
                withNookAnimation(NookTheme.Motion.standard) { expanded.toggle() }
            } label: {
                header
            }
            .buttonStyle(.nookPlain)
            if expanded || !run.waitingQuestions.isEmpty {
                VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    ForEach(Array(run.workflow.steps.enumerated()), id: \.offset) { index, step in
                        if expanded || run.steps[index].status == .waiting {
                            AgentWorkflowStepRow(run: run, index: index, step: step, open: open)
                        }
                    }
                    if expanded { actions }
                }
                .transition(.opacity)
            }
        }
        .padding(NookTheme.Spacing.md)
        .panelCard()
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: NookTheme.Spacing.sm) {
            Image(icon: AgentWorkflowWords.symbol(run.status))
                .font(NookTheme.font(12, .semibold))
                .foregroundStyle(AgentWorkflowWords.tint(run.status))
            VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                Text(run.workflow.name)
                    .font(NookTheme.TextStyle.strong)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(1)
                Text(AgentWorkflowWords.line(run))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: NookTheme.Spacing.sm)
            NookTag(tr("workflow.progress", run.finishedSteps, run.steps.count), tint: AgentWorkflowWords.tint(run.status))
            Image(icon: expanded ? "chevron.up" : "chevron.down")
                .font(NookTheme.font(10, .semibold))
                .foregroundStyle(NookTheme.textTertiary)
        }
        .contentShape(Rectangle())
    }

    private var actions: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            if let error = run.error {
                Text(error)
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.coral)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if run.status.isActive {
                NookGhostButton(title: tr("workflow.stop"), symbol: "stop.circle") { AgentWorkflowRunner.shared.cancel(run.id) }
            } else {
                NookGhostButton(title: tr("workflow.remove"), symbol: "trash") { AgentWorkflowRunner.shared.remove(run.id) }
            }
        }
    }
}

/// One step of a run: its state, title, result, sessions, and its question when it waits for you.
struct AgentWorkflowStepRow: View {
    let run: AgentWorkflowRun
    let index: Int
    let step: AgentWorkflowStep
    let open: (String) -> Void

    var body: some View {
        let state = run.steps[index]
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: NookTheme.Spacing.sm) {
                Image(icon: AgentWorkflowWords.symbol(state.status))
                    .font(NookTheme.font(11, .semibold))
                    .foregroundStyle(AgentWorkflowWords.tint(state.status))
                Text(step.displayTitle)
                    .font(NookTheme.TextStyle.body)
                    .foregroundStyle(state.status == .skipped ? NookTheme.textTertiary : NookTheme.textStrong)
                    .lineLimit(2)
                Spacer(minLength: NookTheme.Spacing.xs)
                Text(AgentWorkflowWords.kind(step))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textTertiary)
            }
            if step.kind == .fanOut, !state.tasks.isEmpty {
                Text(tr("workflow.fanOut.progress", state.tasks.filter { $0.status.isTerminal }.count, state.tasks.count,
                        AgentWorkflowEngine.concurrency(step)))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textTertiary)
            }
            if let error = state.error {
                Text(error)
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.coral)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let result = state.result, !result.isEmpty, step.kind != .question {
                Text(result)
                    .font(step.kind == .shell ? NookTheme.mono(11) : NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            } else if step.kind == .question, let answer = state.result {
                Text(tr("workflow.answered", answer))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
            }
            let sessions = state.tasks.compactMap(\.sessionID)
            if !sessions.isEmpty {
                HStack(spacing: NookTheme.Spacing.xs) {
                    ForEach(Array(sessions.enumerated()), id: \.offset) { number, id in
                        Button(sessions.count == 1 ? tr("workflow.openSession") : tr("workflow.openSessionNumber", number + 1)) {
                            open("run:" + id.uuidString)
                        }
                        .buttonStyle(.nookLink)
                        .font(NookTheme.TextStyle.caption)
                    }
                }
            }
            if state.status == .waiting, step.kind == .question {
                AgentWorkflowQuestion(run: run, index: index, step: step)
            }
        }
        .padding(.leading, NookTheme.Spacing.xs)
    }
}

/// A run's question: the question, then its answers as buttons, or a field for an answer of your own.
struct AgentWorkflowQuestion: View {
    let run: AgentWorkflowRun
    let index: Int
    let step: AgentWorkflowStep
    /// Rarer actions in the "…" menu (View, in the panel's corner).
    var more: [NookNoticeAction] = []
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            Text(step.text)
                .font(NookTheme.TextStyle.strong)
                .foregroundStyle(NookTheme.paper)
                .fixedSize(horizontal: false, vertical: true)
            if step.options.count >= 2 {
                AgentWorkflowAnswerActions(run: run, index: index, step: step, more: more)
            } else {
                HStack(spacing: NookTheme.Spacing.sm) {
                    TextField(tr("workflow.answer.placeholder"), text: $text)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(send)
                    NookPrimaryButton(title: tr("workflow.answer.send"), action: send)
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func send() {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        AgentWorkflowRunner.shared.answer(run.id, step: index, answer: clean)
    }
}

/// The answers of a question as the notice buttons every request uses: the first two in the pill, the rest beside it.
struct AgentWorkflowAnswerActions: View {
    let run: AgentWorkflowRun
    let index: Int
    let step: AgentWorkflowStep
    var more: [NookNoticeAction] = []

    var body: some View {
        let runner = AgentWorkflowRunner.shared
        let actions = step.options.map { option in
            NookNoticeAction(option) { runner.answer(run.id, step: index, answer: option) }
        }
        NookNoticeActions(primary: actions[0], secondary: actions.count > 1 ? actions[1] : nil,
                          extra: Array(actions.dropFirst(2)), more: more)
    }
}

enum AgentWorkflowWords {
    static func line(_ run: AgentWorkflowRun) -> String {
        switch run.status {
        case .running:
            guard let current = run.currentStep else { return tr("workflow.status.running") }
            return tr("workflow.status.at", run.workflow.steps[current].displayTitle)
        case .waiting: return tr("workflow.status.waiting")
        case .completed: return tr("workflow.status.completed")
        case .failed: return tr("workflow.status.failed")
        case .cancelled: return tr("workflow.status.cancelled")
        }
    }

    static func kind(_ step: AgentWorkflowStep) -> String { tr("workflow.kind." + step.kind.rawValue) }

    static func symbol(_ status: AgentWorkflowRun.Status) -> String {
        switch status {
        case .running: return "arrow.triangle.2.circlepath"
        case .waiting: return "questionmark.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle"
        }
    }

    static func tint(_ status: AgentWorkflowRun.Status) -> Color {
        switch status {
        case .running: return NookTheme.iris
        case .waiting: return NookTheme.amber
        case .completed: return NookTheme.mint
        case .failed: return NookTheme.coral
        case .cancelled: return NookTheme.textTertiary
        }
    }

    static func symbol(_ status: AgentWorkflowStepState.Status) -> String {
        switch status {
        case .pending: return "circle"
        case .running: return "circle.dotted"
        case .waiting: return "questionmark.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }

    static func tint(_ status: AgentWorkflowStepState.Status) -> Color {
        switch status {
        case .pending, .skipped: return NookTheme.textTertiary
        case .running: return NookTheme.iris
        case .waiting: return NookTheme.amber
        case .done: return NookTheme.mint
        case .failed: return NookTheme.coral
        }
    }
}
