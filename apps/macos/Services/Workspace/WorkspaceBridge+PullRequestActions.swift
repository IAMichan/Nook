import Foundation

/// The bridge's tools for a pull request's CI and for changing it: `pull_request_ci_logs`, `pull_request_rerun_checks`,
/// `pull_request_update`, and the labels `pull_request_create` adds. Every forge goes through `PullReader`, the reads and
/// actions of the pull request page itself (with their audit entries); GitHub's CI through `GitHubCILogs` and
/// `GitHubActions`, every other forge's through its `PullRequestForgeClient`. Arguments and rules are in
/// WorkspaceBridgePullRequests and BridgePolicy.
extension WorkspaceBridge {
    /// The pull request a call is about, read the way its page reads it.
    private func pullRequestReader(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> (reader: PullReader, detail: PullRequestDetail) {
        guard let app else { throw NookError("Nook is not ready yet.") }
        let url = try await pullRequestURL(arguments, caller)
        guard let reader = PullReader(app: app, address: url.absoluteString) else {
            throw NookError("Nook cannot read \(url.absoluteString): its forge is not connected in Nook (Settings › Connections).")
        }
        return (reader, try await reader.read())
    }

    /// Whether the pull request is in the repository the caller's folder pushes to, with its head on the branch that
    /// folder is on, in that same repository. It only colors the approval card; it never skips it.
    private func isOwn(_ detail: PullRequestDetail, url: URL, _ caller: BridgeCaller) async -> Bool {
        let directory = caller.directory
        let local = BridgePullRequestOwnership.readsLocalFolder(directory: directory, remote: caller.remote)
        let facts = await Task.detached(priority: .userInitiated) { () -> (branch: String?, repository: String?) in
            guard local, let git = GitService.shared else { return (nil, nil) }
            return (git.currentBranch(directory), SourceForge.repository(remoteURL: git.remoteURL(directory))?.key)
        }.value
        // A session on another machine has no folder here to read its repository from, so its pull request never
        // counts as its own without that check: the change goes through the approval card.
        let branch = facts.branch ?? remoteSessionBranch(caller)
        return BridgePullRequestOwnership.isOwn(headBranch: detail.headBranch, headOwner: detail.headOwner,
                                                headRepository: detail.headRepository, callerBranch: branch,
                                                callerRepository: facts.repository,
                                                pullRequestRepository: BridgePullRequestOwnership.repositoryKey(of: url))
    }

    private static func forgeName(_ reader: PullReader) -> String {
        reader.isGitHub ? "GitHub" : (PullRequestRef.parse(reader.url.absoluteString)?.hostName ?? "This forge")
    }

    // MARK: CI logs

    func pullRequestCILogs(_ arguments: [String: Any], _ caller: BridgeCaller) async throws -> BridgeRPC.ToolResult {
        let (reader, detail) = try await pullRequestReader(arguments, caller)
        let only = BridgeArgs.string(arguments["check"])
        let failing = CIFailureExcerpt.failing(detail.checks, only: only)
        guard !failing.isEmpty else {
            let pending = detail.checks.contains { $0.outcome == .pending }
            return BridgeRPC.ToolResult(text: "No failed checks\(only.map { " named like \"\($0)\"" } ?? "") on \(reader.url.absoluteString)"
                                        + (pending ? "; some still run." : "."))
        }
        let jobs: [CIFailedJob]
        if let forge = reader.forge {
            guard detail.features.ciLogs else {
                return .error("\(Self.forgeName(reader))'s API gives no CI job logs. Failed checks: "
                              + failing.map(\.name).joined(separator: ", ") + ".")
            }
            jobs = try await forge.failedJobLogs(detail: detail, only: only)
        } else {
            jobs = await Self.gitHubFailedJobs(failing, detail: detail, url: reader.url)
        }
        return BridgeRPC.ToolResult(text: CIFailureExcerpt.render(jobs, url: reader.url.absoluteString, failing: failing.count))
    }

    /// GitHub: an Actions job's log, or for another app's check its own report (summary, annotations).
    private static func gitHubFailedJobs(_ failing: [PullRequestCheck], detail: PullRequestDetail, url: URL) async -> [CIFailedJob] {
        var result: [CIFailedJob] = []
        for check in failing.prefix(CIFailureExcerpt.maxJobs) {
            if let job = CILogParser.jobID(from: check.url) {
                do {
                    // More than the view's 2,000 lines, so an early error is still there to be found.
                    let log = try await GitHubCILogs.log(repo: detail.repo, jobID: job, lines: CIFailureExcerpt.scanned)
                    let steps = log.steps.filter { $0.outcome == .failing }.map(\.name)
                    let text = log.text ?? ""
                    var note = steps.isEmpty ? "" : "Failed step: " + steps.joined(separator: ", ") + "."
                    if text.isEmpty { note += (note.isEmpty ? "" : " ") + "GitHub has no log for this job yet." }
                    result.append(CIFailedJob(name: check.name, url: check.url, log: CIFailureExcerpt.excerpt(text, omitted: log.omittedLines), note: note))
                } catch {
                    result.append(CIFailedJob(name: check.name, url: check.url, note: error.localizedDescription))
                }
            } else if let report = try? await GitHubCILogs.report(pullRequest: url, check: check), !report.isEmpty {
                result.append(CIFailedJob(name: check.name, url: check.url,
                                          log: String(report.plainText.prefix(CIFailureExcerpt.perJob)),
                                          note: "Not a GitHub Actions job: its own report."))
            } else {
                result.append(CIJobLinks.unreadable(check, forge: "GitHub Actions"))
            }
        }
        return result
    }

    // MARK: Re-running failed checks

    func pullRequestRerunChecks(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        if case .refuse(let reason) = verdict(.pullRequestRerunChecks, caller) { return .error(Self.refusal(reason)) }
        let (reader, detail) = try await pullRequestReader(arguments, caller)
        let target = "\(detail.repo)#\(detail.number)"
        let failing = CIFailureExcerpt.failing(detail.checks, only: nil)
        guard !failing.isEmpty else { return BridgeRPC.ToolResult(text: "\(target) has no failed checks to run again.") }
        if reader.forge != nil, !detail.features.rerunChecks {
            return .error("\(Self.forgeName(reader))'s API cannot run failed CI again. Push a commit to start it anew, or ask the user to re-run it on the forge.")
        }
        let runs = CIJobLinks.gitHubRuns(detail.checks)
        if reader.isGitHub, runs.isEmpty {
            return .error("The failed checks of \(target) are not GitHub Actions runs, so Nook cannot run them again: " + failing.map(\.name).joined(separator: ", ") + ".")
        }
        // Always the user's card; someone else's pull request shows it in red.
        let own = await isOwn(detail, url: reader.url, caller)
        switch verdict(.pullRequestRerunChecks, caller) {
        case .refuse(let reason): return .error(Self.refusal(reason))
        case .ask(let reason):
            let allowed = await ask(caller, tool: .pullRequestRerunChecks, title: tr("bridge.approval.prRerun", caller.agent),
                                    detail: "\(target) · **\(detail.title)**\n\n" + failing.map { "- " + $0.name }.joined(separator: "\n"),
                                    note: reader.url.absoluteString, danger: !own, connection: context.connection)
            guard allowed else {
                audit(.pullRequestRerunChecks, caller, target, "niet toegestaan")
                return .error(Self.refusal(reason))
            }
        case .allow:
            break
        }
        let count: Int
        if let forge = reader.forge {
            do {
                count = try await forge.rerunFailedChecks(detail: detail)
            } catch {
                audit(.pullRequestRerunChecks, caller, target, "error: " + error.localizedDescription)
                throw error
            }
        } else {
            try await reader.rerunFailed(runs, repo: detail.repo)
            count = runs.count
        }
        audit(.pullRequestRerunChecks, caller, target, "\(count) restarted")
        return BridgeRPC.ToolResult(text: "Started \(count) failed \(reader.isGitHub ? "workflow run(s)" : "job(s)") of \(target) again. Use watch_pull_request to hear how they end.")
    }

    // MARK: Changing a pull request

    func pullRequestUpdate(_ arguments: [String: Any], _ caller: BridgeCaller, _ context: Context) async throws -> BridgeRPC.ToolResult {
        let action: BridgePullRequestUpdate.Action
        switch BridgePullRequestUpdate.parse(arguments) {
        case .failure(let error): return .error(error.message)
        case .success(let parsed): action = parsed
        }
        if case .refuse(let reason) = verdict(.pullRequestUpdate, caller) {
            return .error(Self.refusal(reason))
        }
        let (reader, detail) = try await pullRequestReader(arguments, caller)
        let target = "\(detail.repo)#\(detail.number)"
        let changes: [PullRequestAction]
        switch BridgePullRequestUpdate.forgeActions(action, detail: detail, gitHub: reader.isGitHub) {
        case .failure(let error): return .error(error.message)
        case .success(let mapped): changes = mapped
        }
        if case .merge = action {} else if changes.isEmpty {
            return BridgeRPC.ToolResult(text: "Nothing to change on \(target): \(action.summary) is already so.")
        }
        // Always the user's card; merging, closing or someone else's pull request shows it in red.
        let own = await isOwn(detail, url: reader.url, caller)
        switch verdict(.pullRequestUpdate, caller) {
        case .refuse(let reason): return .error(Self.refusal(reason))
        case .ask(let reason):
            let allowed = await ask(caller, tool: .pullRequestUpdate, title: tr("bridge.approval.prUpdate", caller.agent),
                                    detail: "\(target) · `\(detail.headBranch)` → `\(detail.baseBranch)`\n\n**\(detail.title)**\n\n" + Self.approvalLine(action),
                                    note: reader.url.absoluteString, danger: action.isDestructive || !own, connection: context.connection)
            guard allowed else {
                audit(.pullRequestUpdate, caller, "\(target) \(action.summary)", "niet toegestaan")
                return .error(Self.refusal(reason))
            }
        case .allow:
            break
        }
        do {
            if case .merge(let method) = action {
                let merged = try await reader.merge(head: detail.headSHA, method: method)
                audit(.pullRequestUpdate, caller, "\(target) \(action.summary)", merged)
                return BridgeRPC.ToolResult(text: "Merged \(target): \(merged).")
            }
            for change in changes { try await reader.perform(change, detail: detail) }
        } catch {
            audit(.pullRequestUpdate, caller, "\(target) \(action.summary)", "error: " + error.localizedDescription)
            throw error
        }
        audit(.pullRequestUpdate, caller, "\(target) \(action.summary)", "ok")
        return BridgeRPC.ToolResult(text: "Done on \(target): \(action.summary).")
    }

    /// The change as the approval card says it, in the user's language (`action.summary` is the English one for the
    /// agent and the action log).
    private static func approvalLine(_ action: BridgePullRequestUpdate.Action) -> String {
        switch action {
        case .addLabels(let labels): return tr("bridge.approval.prUpdate.addLabels", labels.joined(separator: ", "))
        case .removeLabels(let labels): return tr("bridge.approval.prUpdate.removeLabels", labels.joined(separator: ", "))
        case .ready: return tr("bridge.approval.prUpdate.ready")
        case .draft: return tr("bridge.approval.prUpdate.draft")
        case .requestReviewers(let people): return tr("bridge.approval.prUpdate.requestReviewers", people.map { "@" + $0 }.joined(separator: ", "))
        case .merge(nil): return tr("bridge.approval.prUpdate.merge")
        case .merge(let method?): return tr("bridge.approval.prUpdate.mergeWith", method.rawValue)
        case .close: return tr("bridge.approval.prUpdate.close")
        }
    }

    /// The labels `pull_request_create` was given, added once the pull request exists; approved with it. Returns a
    /// sentence for the answer, "" without labels.
    func addLabels(_ labels: [String], to link: URL, _ caller: BridgeCaller) async -> String {
        guard !labels.isEmpty else { return "" }
        do {
            guard let app, let reader = PullReader(app: app, address: link.absoluteString) else {
                throw NookError("Nook cannot reach this forge to set them.")
            }
            let detail = try await reader.read()
            switch BridgePullRequestUpdate.forgeActions(.addLabels(labels), detail: detail) {
            case .failure(let error): throw NookError(error.message)
            case .success(let changes): for change in changes { try await reader.perform(change, detail: detail) }
            }
            return " Labels: " + labels.joined(separator: ", ") + "."
        } catch {
            audit(.pullRequestCreate, caller, link.absoluteString, "labels: " + error.localizedDescription)
            return " The labels were not set (\(error.localizedDescription)); try pull_request_update."
        }
    }
}
