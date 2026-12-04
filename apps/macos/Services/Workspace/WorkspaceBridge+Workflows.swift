import Foundation

/// `workflow_run`: an agent starts a workflow (one you saved, one from the project's nook.json, or steps it writes
/// itself) and gets its progress back. The workflow's sessions never get more rights than the caller, the user approves
/// the whole outline first unless the session has full rights, its questions go to the user, and its shell commands
/// pass the nook.json trust gate (`AgentWorkflowRunner.runShell`).
extension WorkspaceBridge {
    func workflowRun(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async -> BridgeRPC.ToolResult {
        guard let app else { return .error("Nook is not ready.") }
        let runner = AgentWorkflowRunner.shared
        let wait = (arguments["wait"] as? Bool) ?? false
        let timeout = min(Self.maxWait, max(1, (arguments["timeout_seconds"] as? Int) ?? Self.defaultWait))

        // Reading a run.
        let runID = ((arguments["run_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !runID.isEmpty, arguments["workflow"] == nil, arguments["name"] == nil {
            guard let id = UUID(uuidString: runID), runner.run(id) != nil else {
                return .error("No such workflow run. Use the run_id workflow_run returned.")
            }
            return await report(id, wait: wait, timeout: timeout)
        }

        // The workflow: written inline, or one by name.
        let workflow: AgentWorkflow
        if let inline = arguments["workflow"] as? [String: Any] {
            switch AgentWorkflowParser.parse(inline, origin: .agent) {
            case .success(let value): workflow = value
            case .failure(let problem): return .error(problem.message)
            }
        } else if let name = arguments["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let found = runner.workflow(named: name, folder: caller.directory) else {
                let known = (runner.workflows + runner.projectWorkflows(folder: caller.directory)).map(\.name)
                return .error("No workflow named \"\(name)\". " + (known.isEmpty ? "None is saved; pass workflow with its steps." : "Known: " + known.joined(separator: ", ") + "."))
            }
            // Started by an agent: a saved workflow's commands are still yours, a project's still pass the gate.
            workflow = found
        } else {
            return .error("Pass workflow (its steps), name (a saved or nook.json workflow), or run_id.")
        }
        let input = ((arguments["input"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if case .refuse(let reason) = verdict(.workflowRun, caller) { return .error(Self.refusal(reason)) }
        let parent: WorkspaceRun? = if case .run(let id) = caller.kind { app.workspace.run(id) } else { nil }
        let provider = parent?.provider ?? app.workspace.settings.sessionDefaults(for: caller.directory).provider
        let permission = caller.permission ?? .ask
        do {
            return try await once(.workflowRun, arguments, caller) {
                if case .ask = verdict(.workflowRun, caller) {
                    var detail = "**\(workflow.name)** · \(AgentPathFormat.tilde(caller.directory))\n\n" + AgentWorkflowReport.outline(workflow)
                    if !input.isEmpty { detail += "\n\n" + input }
                    let allowed = await ask(caller, tool: .workflowRun, title: tr("bridge.approval.workflow", caller.agent),
                                            detail: detail, note: tr("bridge.approval.workflowNote"), danger: false,
                                            connection: context.connection)
                    guard allowed else {
                        audit(.workflowRun, caller, workflow.name, "niet toegestaan")
                        return .error(Self.refusal(.delegation))
                    }
                }
                let id: UUID
                do {
                    id = try runner.start(workflow, input: input, folder: caller.directory, provider: provider,
                                          permission: permission, startedBy: Self.startedBy(caller), caller: parent?.id)
                } catch {
                    audit(.workflowRun, caller, workflow.name, "mislukt: \(error.localizedDescription)")
                    return .error(error.localizedDescription)
                }
                audit(.workflowRun, caller, workflow.name, id.uuidString.lowercased())
                return await report(id, wait: wait, timeout: timeout)
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }

    /// A run's progress now, or once it ended or asks you something (at most `timeout` seconds).
    private func report(_ id: UUID, wait: Bool, timeout: Int) async -> BridgeRPC.ToolResult {
        let runner = AgentWorkflowRunner.shared
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while true {
            guard let run = runner.run(id) else { return .error("The workflow run is gone.") }
            if !wait || !run.status.isActive || run.status == .waiting {
                return BridgeRPC.ToolResult(text: AgentWorkflowReport.json(run))
            }
            if Date() >= deadline || Task.isCancelled {
                return BridgeRPC.ToolResult(text: AgentWorkflowReport.json(run, waitTimedOut: true))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}
