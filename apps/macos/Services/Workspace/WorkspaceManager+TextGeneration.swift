import Foundation

/// Text Nook asks for (titles, commit messages, pull requests, the suggested next prompt): written by the generator
/// chosen for its task in Settings (`TextGenerator`), by default the session's own agent, otherwise whichever connected
/// agent can answer. Nil when none can.
extension WorkspaceManager {
    /// `task` picks the generator (nil: always an agent, as for review guides, which read the whole diff); `model` is
    /// the Claude model of the agent route (a small one by default) and `effort` its effort; `timeout` how long the
    /// call may take.
    func generateText(_ prompt: String, schema: [String: Any], task: TextTask?, prefer provider: RunProvider?, profileID: String?,
                      cwd: String, model: String? = nil, effort: String? = nil, timeout: TimeInterval = 120) async -> [String: Any]? {
        if let task, case .api(let api, let apiModel, let key) = TextGenerationRoute.resolve(settings.textGenerator(for: task),
                                                                                            key: { SecretStore.read($0.keyAccount) }) {
            // A failed request leaves the text to the caller's fallback, as an agent that gave no answer does: a key
            // you chose for this should not quietly turn into a run on your subscription.
            return try? await TextGeneratorAPI.generate(provider: api, model: apiModel, key: key, prompt: prompt, schema: schema,
                                                        maxTokens: task.maxTokens, timeout: min(timeout, 90))
        }
        return await generateWithAgent(prompt, schema: schema, prefer: provider, profileID: profileID, cwd: cwd, model: model,
                                       effort: effort, timeout: timeout)
    }

    private func resolveTextProfile(for pick: RunProvider, preferred: RunProvider?, profileID: String?) -> String? {
        if pick == preferred, let profileID, !profileID.isEmpty { return profileID }
        switch pick {
        case .acp:
            return CustomAgents.load().first?.profileID
        case .claude, .codex, .gemini, .opencode, .cursor, .grok, .antigravity, .pi:
            return pick.kind.rawValue
        }
    }

    private func generateWithAgent(_ prompt: String, schema: [String: Any], prefer provider: RunProvider?, profileID: String?,
                                   cwd: String, model: String?, effort: String?, timeout: TimeInterval) async -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        let candidates: [(provider: RunProvider, profileID: String, executable: String)] = TextGeneration.providerOrder(prefer: provider).compactMap { pick in
            guard let resolvedProfile = resolveTextProfile(for: pick, preferred: provider, profileID: profileID),
                  let executable = executable(pick, profileID: resolvedProfile) else { return nil }
            return (pick, resolvedProfile, executable)
        }
        for (index, candidate) in candidates.enumerated() {
            guard !Task.isCancelled else { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 1 else { break }
            let attemptTimeout = TextGeneration.attemptTimeout(remaining: remaining, total: timeout,
                                                               hasFallback: index + 1 < candidates.count)
            if let answer = await runAgentTextGeneration(candidate.provider, profileID: candidate.profileID,
                                                         executable: candidate.executable, prompt: prompt, schema: schema,
                                                         cwd: cwd, model: model, effort: effort, timeout: attemptTimeout) {
                return answer
            }
        }
        return nil
    }

    private func runAgentTextGeneration(_ provider: RunProvider, profileID: String, executable: String, prompt: String,
                                        schema: [String: Any], cwd: String, model: String?, effort: String?,
                                        timeout: TimeInterval) async -> [String: Any]? {
        switch provider {
        case .claude:
            return await runHeadlessTextGeneration(engine: .claude, profileID: profileID, executable: executable, prompt: prompt,
                                                   schema: schema, cwd: cwd, model: model, effort: effort, timeout: timeout)
        case .codex:
            return await runHeadlessTextGeneration(engine: .codex, profileID: profileID, executable: executable, prompt: prompt,
                                                   schema: schema, cwd: cwd, model: nil, effort: effort, timeout: timeout)
        case .pi:
            return await runHeadlessTextGeneration(engine: .pi, profileID: profileID, executable: executable, prompt: prompt,
                                                   schema: schema, cwd: cwd, model: nil, effort: effort, timeout: timeout)
        case .gemini:
            let deadline = Date().addingTimeInterval(timeout)
            if !acpFallback.contains(executable) {
                let acpBudget = TextGeneration.attemptTimeout(remaining: timeout, total: timeout, hasFallback: true)
                if let answer = await generateWithAcp(.gemini, profileID: profileID, prompt: prompt, schema: schema, timeout: acpBudget) {
                    return answer
                }
            }
            guard !Task.isCancelled else { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 1 else { return nil }
            return await runHeadlessTextGeneration(engine: .gemini, profileID: profileID, executable: executable, prompt: prompt,
                                                   schema: schema, cwd: cwd, model: nil, effort: effort, timeout: remaining)
        case .antigravity, .opencode, .cursor, .grok, .acp:
            return await generateWithAcp(provider, profileID: profileID, prompt: prompt, schema: schema, timeout: timeout)
        }
    }

    private func runHeadlessTextGeneration(engine: TextGeneration.Engine, profileID: String, executable: String, prompt: String,
                                           schema: [String: Any], cwd: String, model: String?, effort: String?,
                                           timeout: TimeInterval) async -> [String: Any]? {
        let environment = accountEnvironment(profileID)
        let schemaBox = JSONBox(schema)
        let work = Task.detached(priority: .utility) {
            await TextGenerationRunner.run(engine: engine, executable: executable, environment: environment, prompt: prompt,
                                           schema: schemaBox.dictionary, cwd: cwd, timeout: timeout, model: model, effort: effort)
        }
        // A detached task does not inherit cancellation: pass it on, so a cancelled request stops its agent process.
        return await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
    }

    /// Runs a quick ACP prompt with an agent (Antigravity, Gemini CLI, OpenCode, Cursor, Grok, or a custom ACP agent)
    /// in a temporary scratch folder, without MCP bridge, and parses the structured answer from its reply.
    func generateWithAcp(_ provider: RunProvider, profileID: String, prompt: String, schema: [String: Any] = [:],
                         timeout: TimeInterval = 120) async -> [String: Any]? {
        switch provider {
        case .antigravity:
            guard hasAntigravityLogin(profileID) else { return nil }
        case .claude, .codex, .gemini, .opencode, .cursor, .grok, .pi, .acp:
            break
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(TextGenerationRunner.folderPrefix + UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)) != nil else { return nil }

        guard let client = startAcpProbe(provider, profileID: profileID, folder: temp) else {
            try? FileManager.default.removeItem(at: temp)
            return nil
        }

        final class ResponseCollector: @unchecked Sendable {
            private let lock = NSLock()
            private let schema: JSONBox
            private var message = ""
            private var thought = ""
            init(schema: [String: Any]) { self.schema = JSONBox(schema) }
            func appendMessage(_ text: String) { lock.withLock { message += text } }
            func appendThought(_ text: String) { lock.withLock { thought += text } }
            func result() -> [String: Any]? {
                lock.withLock {
                    TextGeneration.acpAnswer(message: message, thought: thought, schema: schema.dictionary)
                }
            }
        }

        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
        }

        let collector = ResponseCollector(schema: schema)
        client.onMessage = { _, events in
            for event in events {
                switch event {
                case .messageChunk(let text):
                    collector.appendMessage(text)
                case .thoughtChunk(let text):
                    collector.appendThought(text)
                case .permission(let rpcID, _, _):
                    client.respond(rpcID, AcpRPC.cancelledOutcome)
                case .elicitation(let rpcID, _, _, _):
                    client.respond(rpcID, AcpRPC.elicitationOutcome(nil))
                case .unsupportedRequest(let rpcID):
                    client.respondError(rpcID, message: "Not supported.")
                default:
                    break
                }
            }
        }

        let fullPrompt = schema.isEmpty ? prompt : TextGeneration.structuredPrompt(prompt, schema: schema)
        let deadline = Date().addingTimeInterval(timeout)
        @Sendable func stepTimeout() -> TimeInterval { max(1, min(15, deadline.timeIntervalSinceNow)) }
        @Sendable func promptTimeout() -> TimeInterval { max(1, deadline.timeIntervalSinceNow) }

        let once = Once()
        let cleanupOnce = Once()
        @Sendable func disposeResources() {
            guard cleanupOnce.claim() else { return }
            client.stop()
            try? FileManager.default.removeItem(at: temp)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                @Sendable func finish(_ answer: [String: Any]?, sessionID: String? = nil, capabilities: AcpSessionCapabilities? = nil) {
                    guard once.claim() else { return }
                    continuation.resume(returning: answer)
                    if let sessionID, let method = capabilities.flatMap(AcpModelProbe.cleanup) {
                        client.request(method, ["sessionId": sessionID], timeout: 2) { _ in disposeResources() }
                    } else {
                        disposeResources()
                    }
                }

                client.onExit = { _, _ in
                    finish(collector.result())
                }

                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                    finish(nil)
                }

                client.request("initialize", AcpRPC.initializeParams(), timeout: stepTimeout()) { result in
                    guard case .success(let initResponse) = result else { return finish(nil) }
                    let capabilities = AcpSessionCapabilities(initialize: initResponse.dictionary)

                    @Sendable func startPrompt() {
                        let params = AcpRPC.sessionParams(cwd: temp.path, bridge: nil, loadID: nil)
                        client.request("session/new", params, timeout: stepTimeout()) { sessionResult in
                            guard case .success(let response) = sessionResult,
                                  let sessionID = response.dictionary["sessionId"] as? String else {
                                return finish(nil)
                            }
                            let attachments: [[String: Any]] = []
                            client.request("session/prompt", AcpRPC.promptParams(sessionID: sessionID, text: fullPrompt, attachments: attachments),
                                           timeout: promptTimeout()) { _ in
                                finish(collector.result(), sessionID: sessionID, capabilities: capabilities)
                            }
                        }
                    }

                    switch provider {
                    case .antigravity:
                        client.request("authenticate", ["methodId": AntigravityAcp.authMethod], timeout: stepTimeout()) { authResult in
                            guard case .success = authResult else { return finish(nil) }
                            startPrompt()
                        }
                    case .claude, .codex, .gemini, .opencode, .cursor, .grok, .pi, .acp:
                        startPrompt()
                    }
                }
            }
        } onCancel: {
            disposeResources()
        }
    }

    /// A title for a new session from its first message, in place of the first line Nook shows until then. It is
    /// dropped when you renamed the session meanwhile. With the user's title rules (Settings, or the project's own). The
    /// same answer names the session's worktree branch in English, in place of the words Nook took from the prompt (see
    /// `renameBranch`).
    func generateTitle(_ id: UUID) {
        guard let run = run(id) else { return }
        let renamesBranch = !run.isRemote && run.worktreePath != nil && run.branch.flatMap { WorktreeNaming.renamedBranch($0, slug: "x") } != nil
        guard settings.autoTitles || renamesBranch else { return }
        writeTitle(run, later: [], announce: false, renamesBranch: renamesBranch)
    }

    /// "Regenerate title" from the session menu or the command palette: a new title from the first message and the
    /// latest ones, also when automatic titles are off. Says so when no agent could write one. The branch keeps its name.
    func regenerateTitle(_ id: UUID) {
        guard let run = run(id), !regeneratingTitles.contains(id) else { return }
        loadTimeline(id)
        let messages = timeline(id).filter { $0.kind == .user }.map(\.text)
        // The first message is the task itself; what came after says where the session went.
        writeTitle(run, later: Array(messages.dropFirst()), announce: true, renamesBranch: false)
    }

    private func writeTitle(_ run: WorkspaceRun, later: [String], announce: Bool, renamesBranch: Bool) {
        let id = run.id
        let seed = run.title
        let instructions = settings.sessionDefaults(for: run.projectPath.isEmpty ? run.workingDirectory : run.projectPath).titleInstructions
        let prompt = TextGeneration.titlePrompt(message: run.task, later: later, instructions: instructions)
        if announce { regeneratingTitles.insert(id) }
        Task { [weak self] in
            guard let self else { return }
            let answer = await self.generateText(prompt, schema: TextGeneration.titleSchema, task: .titles, prefer: run.provider, profileID: run.profileID,
                                                 cwd: run.isRemote ? NSHomeDirectory() : run.workingDirectory)
            if announce { self.regeneratingTitles.remove(id) }
            if renamesBranch, let raw = answer?["branch"] as? String, let slug = TextGeneration.branchSlug(raw) {
                await self.renameBranch(id, from: run.branch ?? "", slug: slug)
            }
            // A title written on its own only with automatic titles on; one you asked for always.
            guard announce || self.settings.autoTitles else { return }
            guard let raw = answer?["title"] as? String, let title = TextGeneration.title(raw) else {
                if announce { ToastCenter.shared.error(tr("ws.title.regenerateFailed")) }
                return
            }
            guard self.run(id)?.title == seed else { return }
            self.update(id) { $0.title = title }
        }
    }

    /// Gives a worktree session's branch the agent-written slug once its worktree exists, as long as the branch is
    /// still the one Nook named and was never pushed. The worktree's folder keeps its name: the agent is working in it.
    func renameBranch(_ id: UUID, from branch: String, slug: String) async {
        guard let git = gitService, let new = WorktreeNaming.renamedBranch(branch, slug: slug) else { return }
        while run(id)?.status == .preparing { try? await Task.sleep(for: .milliseconds(250)) }
        guard let run = run(id), run.branch == branch, let root = run.repoRoot, run.worktreePath != nil else { return }
        let renamed = (try? await FolderLease.shared.run(FolderLease.key(root), priority: .utility) {
            try git.renameUnpublishedBranch(branch, to: new, in: root)
        }) != nil
        guard renamed, self.run(id)?.branch == branch else { return }
        update(id) { $0.branch = new }
        append(id, RunEvent(kind: .system, text: tr("ws.event.branchRenamed", new)))
    }
}

extension WorkspaceManager {
    /// A review guide for a pull request (`PullRequestReviewGuide`), written by Claude Code (a larger model, it reads the
    /// whole diff) or Codex from what GitHub returned, without tools and outside any project folder. Nil when neither
    /// agent is connected or the answer holds no stop.
    func writeReviewGuide(_ detail: PullRequestDetail) async -> PullRequestReviewGuide? {
        let instructions = UserDefaults.standard.string(forKey: PullRequestReviewGuides.instructionsKey) ?? ""
        let prompt = PullRequestReviewGuide.prompt(
            title: detail.title, body: detail.body, base: detail.baseBranch, head: detail.headBranch,
            commits: detail.commits.map { "\($0.shortSHA) \($0.subject)" },
            files: detail.files.map { ($0.path, $0.status, $0.patch) }, instructions: instructions)
        guard let answer = await generateText(prompt, schema: PullRequestReviewGuide.schema, task: nil, prefer: nil, profileID: nil,
                                              cwd: NSHomeDirectory(), model: "sonnet", timeout: 300) else { return nil }
        return PullRequestReviewGuide.parse(answer, files: detail.files.map(\.path), headSHA: detail.headSHA)
    }
}
