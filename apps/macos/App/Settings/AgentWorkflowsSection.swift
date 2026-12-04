import SwiftUI

/// Settings › Automation › Workflows: your saved workflows (`AgentWorkflowRunner.workflows`), each to run in a project,
/// edit as JSON, or delete, and a new one from an example. Runs show in the Agents tab (`AgentWorkflowRunsStrip`).
struct AgentWorkflowsSection: View {
    @ObservedObject private var runner = AgentWorkflowRunner.shared
    @State private var editing: AgentWorkflow?
    @State private var running: AgentWorkflow?

    var body: some View {
        Section {
            if runner.workflows.isEmpty {
                ListEmptyNote(tr("workflow.settings.empty"))
            } else {
                ForEach(runner.workflows) { workflow in
                    LabeledContent {
                        HStack(spacing: NookTheme.Spacing.sm) {
                            Button(tr("workflow.settings.run")) { running = workflow }
                            Button(tr("workflow.settings.edit")) { editing = workflow }
                            Button(tr("workflow.settings.delete")) { runner.delete(workflow.id) }
                        }
                        .controlSize(.small)
                    } label: {
                        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
                            Text(workflow.name)
                                .font(NookTheme.TextStyle.body)
                                .foregroundStyle(NookTheme.paper)
                            Text(AgentWorkflowSummary.line(workflow))
                                .font(NookTheme.TextStyle.caption)
                                .foregroundStyle(NookTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            Button(tr("workflow.settings.new")) { editing = AgentWorkflowSummary.example }
        } header: {
            SettingsSectionTitle(tr("workflow.settings.title"), info: tr("workflow.settings.help"))
        }
        .sheet(item: $editing) { workflow in
            AgentWorkflowEditor(workflow: workflow) { editing = nil }
        }
        .sheet(item: $running) { workflow in
            AgentWorkflowRunSheet(workflow: workflow) { running = nil }
        }
    }
}

enum AgentWorkflowSummary {
    /// "4 steps · ask, shell, fan-out"
    static func line(_ workflow: AgentWorkflow) -> String {
        let kinds = Array(Set(workflow.steps.map(\.kind))).sorted { $0.rawValue < $1.rawValue }.map(AgentWorkflowWords.kind)
        return tr("workflow.settings.steps", workflow.steps.count) + " · " + kinds.joined(separator: ", ")
    }

    /// The workflow a new one starts from: every kind of step once, to change or remove.
    static var example: AgentWorkflow {
        AgentWorkflow(name: tr("workflow.example.name"), steps: [
            stepWith(AgentWorkflowStep(id: "plan", kind: .agent, text: "Plan how to do this, without changing files: {{input}}")) { $0.plan = true },
            stepWith(AgentWorkflowStep(id: "go", kind: .question, text: "Go ahead with this plan?")) {
                $0.options = ["Yes", "No"]
                $0.stopOn = ["No"]
            },
            stepWith(AgentWorkflowStep(id: "build", kind: .agent, text: "Carry out this plan: {{steps.plan.result}}")) { $0.worktree = true },
            AgentWorkflowStep(id: "test", kind: .shell, text: "make test"),
            stepWith(AgentWorkflowStep(id: "review", kind: .fanOut, text: "Review the change on the current branch for {{item}}.")) {
                $0.items = ["correctness", "security", "performance"]
                $0.concurrency = 2
                $0.plan = true
            },
            AgentWorkflowStep(id: "summary", kind: .join, text: "Combine these reviews into one list of what to fix: {{results}}"),
        ])
    }

    private static func stepWith(_ step: AgentWorkflowStep, _ change: (inout AgentWorkflowStep) -> Void) -> AgentWorkflowStep {
        var step = step
        change(&step)
        return step
    }
}

/// A workflow as JSON text, checked when you save it (`AgentWorkflowParser`).
struct AgentWorkflowEditor: View {
    let workflow: AgentWorkflow
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            Text(tr("workflow.editor.title"))
                .font(NookTheme.TextStyle.heading)
                .foregroundStyle(NookTheme.paper)
            Text(tr("workflow.editor.help"))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(NookTheme.mono(12))
                .scrollContentBackground(.hidden)
                .padding(NookTheme.Spacing.sm)
                .cardBackground(NookTheme.well, stroke: NookTheme.line, radius: NookTheme.Radius.control)
                .frame(minHeight: 320)
            if let problem { SettingNote(problem, tone: .error) }
            HStack {
                Spacer()
                NookGhostButton(title: tr("button.cancel"), action: close)
                NookPrimaryButton(title: tr("workflow.editor.save"), action: save)
            }
        }
        .padding(NookTheme.Spacing.xl)
        .frame(width: 620)
        .onAppear { text = AgentWorkflowParser.text(workflow) }
    }

    private func save() {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            problem = tr("workflow.editor.invalidJSON")
            return
        }
        switch AgentWorkflowParser.parse(object, origin: .user, id: workflow.id) {
        case .failure(let failure):
            problem = failure.message
        case .success(let parsed):
            AgentWorkflowRunner.shared.save(parsed)
            close()
        }
    }
}

/// Runs a workflow: the project it works in and the text for `{{input}}`.
struct AgentWorkflowRunSheet: View {
    let workflow: AgentWorkflow
    let close: () -> Void
    @ObservedObject private var settings = WorkspaceSettings.shared
    @State private var folder = ""
    @State private var input = ""
    @State private var problem: String?

    private var folders: [String] {
        var seen: Set<String> = []
        return (settings.favoriteProjects + settings.recentProjects).filter { seen.insert($0).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            Text(tr("workflow.run.title", workflow.name))
                .font(NookTheme.TextStyle.heading)
                .foregroundStyle(NookTheme.paper)
            Text(AgentWorkflowReport.outline(workflow))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker(tr("workflow.run.folder"), selection: $folder) {
                ForEach(folders, id: \.self) { path in
                    Text(settings.projectDisplayName(path)).tag(path)
                }
            }
            TextField(tr("workflow.run.input"), text: $input, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
            if let problem { SettingNote(problem, tone: .error) }
            HStack {
                Spacer()
                NookGhostButton(title: tr("button.cancel"), action: close)
                NookPrimaryButton(title: tr("workflow.settings.run"), action: run)
                    .disabled(folder.isEmpty)
            }
        }
        .padding(NookTheme.Spacing.xl)
        .frame(width: 520)
        .onAppear { if folder.isEmpty { folder = settings.lastProject.isEmpty ? (folders.first ?? "") : settings.lastProject } }
    }

    private func run() {
        do {
            try AgentWorkflowLaunch.start(workflow, input: input, folder: folder)
            close()
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Starting a workflow yourself (Settings, the command palette): the folder's default agent and its starting rights.
@MainActor
enum AgentWorkflowLaunch {
    static func start(_ workflow: AgentWorkflow, input: String, folder: String) throws {
        let defaults = WorkspaceSettings.shared.composerDefaults(for: folder)
        try AgentWorkflowRunner.shared.start(workflow, input: input, folder: folder, provider: defaults.provider,
                                             permission: defaults.permission(for: defaults.provider),
                                             startedBy: tr("workflow.startedBy.you"))
    }
}
