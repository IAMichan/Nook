import XCTest

/// Titles, commit messages and pull requests written by a headless agent.
final class TextGenerationTests: XCTestCase {
    func testPrompts() {
        let title = TextGeneration.titlePrompt(message: "Fix de login op mobiel")
        XCTAssertTrue(title.hasSuffix("User message:\nFix de login op mobiel"))
        XCTAssertTrue(title.contains("3-8 words, fewer than 40 characters."))
        let commit = TextGeneration.commitPrompt(branch: nil, files: "M\ta.swift", patch: String(repeating: "x", count: 40_010))
        XCTAssertTrue(commit.contains("Branch: (detached)"))
        XCTAssertTrue(commit.contains("write subject and body in English"))
        XCTAssertTrue(commit.hasSuffix("\n\n[truncated]"), "a long patch is cut off with a marker")
        let pr = TextGeneration.pullRequestPrompt(base: "main", head: "feat", commits: "abc fix", stat: "1 file", patch: "+x", template: nil)
        XCTAssertTrue(pr.contains("'## Summary' and '## Testing'"))
        XCTAssertTrue(pr.contains("write title and body in English"))
        let templated = TextGeneration.pullRequestPrompt(base: "main", head: "feat", commits: "", stat: "", patch: "", template: "## Summary\n")
        XCTAssertTrue(templated.contains("Repository change request template:\n## Summary"))
        XCTAssertTrue(templated.contains("write 'None'"), "a body without issues still keeps the issues section")
        XCTAssertTrue(templated.contains("'Not run yet'"), "testing says what ran instead of ticking boxes it cannot know")
        XCTAssertFalse(templated.contains("Repository rules for change requests"), "no rules, no section")
        let ruled = TextGeneration.pullRequestPrompt(base: "main", head: "feat", commits: "", stat: "", patch: "", template: "## Summary\n",
                                                     guidelines: "No other headings than the template's.")
        XCTAssertTrue(ruled.contains("Repository rules for change requests:\nNo other headings than the template's."))
        XCTAssertTrue(ruled.contains("come first"), "the repository's rules win over Nook's defaults")
    }

    func testPullRequestBodyKeepsEveryTemplateSectionInOrder() {
        let template = "## Summary\n\n## Related issues\n\n<!-- Closes #1 -->\n\n## Why\n\n## Testing\n\n- [ ] Build succeeds"
        XCTAssertEqual(TextGeneration.pullRequestTemplateBody(template),
                       "## Summary\n\n## Related issues\n\n## Why\n\n## Testing\n\n- [ ] Build succeeds")
        let good = "## Summary\n- a\n\n## Related issues\nNone\n\n## Why\nb\n\n## Testing\n- [x] Build succeeds"
        XCTAssertEqual(TextGeneration.conformPullRequestBody(good, template: template), good, "a body that follows it stays as it is")
        XCTAssertEqual(TextGeneration.missingTemplateHeadings(body: good, template: template), [])

        let partial = "## Why\nb\n\n## Summary\n- a\n\n## Changes\n- c"
        XCTAssertEqual(TextGeneration.missingTemplateHeadings(body: partial, template: template), ["## Related issues", "## Testing"])
        XCTAssertEqual(TextGeneration.conformPullRequestBody(partial, template: template),
                       "## Summary\n\n- a\n\n## Related issues\n\nNone\n\n## Why\n\nb\n\n## Testing\n\nNone\n\n## Changes\n\n- c")
        XCTAssertEqual(TextGeneration.conformPullRequestBody(partial, template: nil), partial)
    }

    func testTitleRulesAndLaterMessages() {
        let plain = TextGeneration.titlePrompt(message: "Fix login", later: [" ", ""], instructions: "  ")
        XCTAssertEqual(plain, TextGeneration.titlePrompt(message: "Fix login"), "empty rules and messages change nothing")
        let ruled = TextGeneration.titlePrompt(message: "Fix login", instructions: "Start with the ticket number")
        XCTAssertTrue(ruled.contains("The user's own rules for titles"))
        XCTAssertTrue(ruled.hasSuffix("Start with the ticket number\n\nUser message:\nFix login"), "the rules come before the message")
        XCTAssertTrue(ruled.contains("3-8 words"), "Nook's own rules stay")
        let later = TextGeneration.titlePrompt(message: "Fix login", later: ["a", "b", "c", "now the signup page"])
        XCTAssertTrue(later.contains("User message:\nFix login\n\nThe session went on"))
        XCTAssertTrue(later.hasSuffix("- b\n- c\n- now the signup page"), "only the last three, in order")
        XCTAssertFalse(later.contains("- a\n"))
    }

    func testCommands() {
        let claude = TextGeneration.claudeArguments(schema: TextGeneration.titleSchema)
        XCTAssertEqual(value(after: "--model", in: claude), "haiku")
        XCTAssertEqual(value(after: "--system-prompt", in: claude), TextGeneration.system,
                       "replaces the coding agent's 24k-token system prompt")
        XCTAssertEqual(value(after: "--setting-sources", in: claude), "local",
                       "does not load the user's CLAUDE.md or plugins")
        XCTAssertEqual(value(after: "--tools", in: claude), "", "no tools: it only answers")
        XCTAssertEqual(value(after: "--settings", in: claude), #"{"disableAllHooks":true}"#, "never shows up in the notch")
        XCTAssertTrue(value(after: "--json-schema", in: claude)?.contains("needsRefinement") == true)
        XCTAssertTrue(claude.contains("--no-session-persistence"), "never shows up in the session list")
        XCTAssertTrue(TextGenerationRunner.isScratchFolder("/private/var/folders/x/T/nook-text-937351B9-A5B9"))
        XCTAssertFalse(TextGenerationRunner.isScratchFolder("/Users/me/Code/nook"))
        XCTAssertTrue(TextGenerationRunner.isScratchFolder("/private/var/folders/x/T/nook-text-937351B9-A5B9/"), "a trailing slash")
        // The brain's conversations (kept for --resume) are Nook's, never earlier sessions of the user's.
        let temp = "/var/folders/x/T/"
        XCTAssertTrue(NookPaths.isOwnScratch("/private/var/folders/x/T/nook-brain", temporaryDirectory: temp))
        XCTAssertTrue(NookPaths.isOwnScratch("/var/folders/x/T/nook-brain/run-937351B9", temporaryDirectory: temp))
        XCTAssertTrue(NookPaths.isOwnScratch("/private/var/folders/x/T/nook-models/", temporaryDirectory: temp))
        XCTAssertFalse(NookPaths.isOwnScratch("/Users/me/Code/nook-brain", temporaryDirectory: temp))
        XCTAssertFalse(NookPaths.isOwnScratch("/var/folders/x/T/nook-brainstorm", temporaryDirectory: temp))
        let codex = TextGeneration.codexArguments(schemaPath: "/t/s.json", outputPath: "/t/a.txt")
        XCTAssertEqual(codex.first, "exec")
        XCTAssertTrue(codex.contains("--ignore-user-config"))
        XCTAssertTrue(codex.contains("--ignore-rules"))
        XCTAssertTrue(codex.contains("features.shell_tool=false"))
        XCTAssertTrue(codex.contains(#"web_search="disabled""#))
        XCTAssertEqual(value(after: "-s", in: codex), "read-only")
        XCTAssertTrue(codex.contains("--ephemeral"))
        XCTAssertEqual(codex.last, "-", "the prompt goes on stdin")
    }

    func testAnswers() {
        XCTAssertEqual(TextGeneration.claudeAnswer(#"{"type":"result","result":"","structured_output":{"title":"Login op mobiel","needsRefinement":false}}"#)?["title"] as? String,
                       "Login op mobiel")
        XCTAssertEqual(TextGeneration.claudeAnswer(#"[{"type":"system"},{"type":"result","result":"```json\n{\"title\":\"X\"}\n```"}]"#)?["title"] as? String, "X")
        XCTAssertNil(TextGeneration.claudeAnswer("not json"))
    }

    func testCleanUp() {
        XCTAssertEqual(TextGeneration.title("  \"`Mobiele   login`\"\nextra"), "Mobiele login")
        XCTAssertEqual(TextGeneration.title(#"{"title":"Uit JSON"}"#), "Uit JSON")
        XCTAssertNil(TextGeneration.title("New thread"))
        XCTAssertEqual(TextGeneration.branchSlug(" Fix Safari login! "), "fix-safari-login")
        XCTAssertEqual(TextGeneration.branchSlug("nook/clearer-worktree-branch-names-for-every-new-session"), "nook-clearer-worktree-branch-names")
        XCTAssertNil(TextGeneration.branchSlug("  ?! "))
        XCTAssertNil(TextGeneration.title("  "))
        XCTAssertEqual(TextGeneration.title(String(repeating: "a", count: 130))?.count, 120)
        XCTAssertEqual(TextGeneration.commitSubject("Add login retry...\n\nbody"), "Add login retry")
        XCTAssertEqual(TextGeneration.commitSubject(""), "Update project files")
        XCTAssertEqual(TextGeneration.commitSubject(String(repeating: "b", count: 90)).count, 72)
        XCTAssertEqual(TextGeneration.pullRequestTitle("\n"), "Update project changes")
    }

    func testRunnerWithAFakeClaude() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("claude")
        // Reads the prompt from stdin and answers with the last word of it as the title.
        try """
        #!/bin/sh
        last=$(cat | tail -n 1)
        printf '{"type":"result","structured_output":{"title":"%s","needsRefinement":false}}\\n' "$last"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let answer = await TextGenerationRunner.run(engine: .claude, executable: script.path, environment: [:], prompt: "regel een\nZoekfunctie",
                                              schema: TextGeneration.titleSchema, cwd: folder.path, timeout: 20)
        XCTAssertEqual(answer?["title"] as? String, "Zoekfunctie")
    }

    func testProviderOrderCoversEveryAgent() {
        let base = TextGeneration.providerOrder(prefer: nil)
        XCTAssertEqual(Set(base), Set(RunProvider.allCases), "every coding agent can write text on the agent route")
        XCTAssertEqual(base.count, RunProvider.allCases.count, "no duplicate providers")
        for provider in RunProvider.allCases {
            let order = TextGeneration.providerOrder(prefer: provider)
            XCTAssertEqual(order.first, provider, "\(provider.rawValue) is tried first for its own sessions")
            XCTAssertEqual(Set(order), Set(RunProvider.allCases))
        }
    }

    func testAttemptTimeoutBudgetsFallback() {
        XCTAssertEqual(TextGeneration.attemptTimeout(remaining: 55, total: 60, hasFallback: false), 55)
        XCTAssertEqual(TextGeneration.attemptTimeout(remaining: 55, total: 60, hasFallback: true), 30,
                       "a stalled primary agent leaves time for a fallback agent")
        XCTAssertEqual(TextGeneration.attemptTimeout(remaining: 12, total: 60, hasFallback: true), 12,
                       "never exceeds remaining budget")
        XCTAssertEqual(TextGeneration.attemptTimeout(remaining: 25, total: 25, hasFallback: true), 20,
                       "keeps a minimum attempt floor of 20s when budget allows")
    }

    func testStructuredPromptAndAcpAnswerParsing() {
        let prompt = TextGeneration.structuredPrompt("Predict next message", schema: NextPromptSuggestion.schema)
        XCTAssertTrue(prompt.contains("Do not use tools."))
        XCTAssertTrue(prompt.contains("prompt (string)"))

        XCTAssertEqual(TextGeneration.acpAnswer(message: #"{"prompt":"Run the unit tests"}"#, thought: "", schema: NextPromptSuggestion.schema)?["prompt"] as? String,
                       "Run the unit tests")
        XCTAssertEqual(TextGeneration.acpAnswer(message: "```json\n{\"prompt\":\"Check git diff\"}\n```", thought: "", schema: NextPromptSuggestion.schema)?["prompt"] as? String,
                       "Check git diff")
        XCTAssertEqual(TextGeneration.acpAnswer(message: "<think>hmm</think>\nRun the tests", thought: "", schema: NextPromptSuggestion.schema)?["prompt"] as? String,
                       "Run the tests", "plain text works for a one-key schema")
        XCTAssertNil(TextGeneration.acpAnswer(message: "Run the tests", thought: "", schema: TextGeneration.commitSchema),
                     "multi-key schema requires JSON")
        XCTAssertNil(TextGeneration.acpAnswer(message: #"{"other":"value"}"#, thought: "", schema: NextPromptSuggestion.schema),
                     "JSON lacking the schema's required key is rejected so fallbacks run")
        XCTAssertEqual(TextGeneration.acpAnswer(message: "", thought: #"thinking {"prompt":"Ship it"}"#, schema: NextPromptSuggestion.schema)?["prompt"] as? String,
                       "Ship it", "schema-matching JSON in thought is accepted when message is empty")
        XCTAssertNil(TextGeneration.acpAnswer(message: "", thought: "Let me check the files first", schema: NextPromptSuggestion.schema),
                     "plain reasoning text in thought must never become a prompt suggestion")
        XCTAssertNil(TextGeneration.acpAnswer(message: "", thought: #"{"mode":"fast"}"#, schema: NextPromptSuggestion.schema),
                     "unrelated JSON in thought is ignored")
    }

    func testPiAndGeminiArgumentsAndParsing() {
        let piArgs = TextGeneration.piArguments(effort: "low")
        XCTAssertTrue(piArgs.contains("--mode"))
        XCTAssertEqual(value(after: "--mode", in: piArgs), "rpc")
        XCTAssertTrue(piArgs.contains("--no-session"))
        XCTAssertTrue(piArgs.contains("--no-extensions"))
        XCTAssertEqual(value(after: "--thinking", in: piArgs), "low")
        XCTAssertFalse(TextGeneration.piArguments(effort: "invalid").contains("--thinking"))

        let piLines = [
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"{\"prompt\":\"Add "}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"tests\"}"}}"#,
            #"{"type":"message_update","assistantMessageEvent":{"type":"text_end","content":"{\"prompt\":\"Add tests\"}"}}"#,
            #"{"type":"agent_settled","aborted":false}"#,
        ]
        XCTAssertEqual(TextGeneration.piAnswer(piLines, schema: NextPromptSuggestion.schema)?["prompt"] as? String, "Add tests")

        let geminiArgs = TextGeneration.geminiArguments(prompt: "Predict next", schema: NextPromptSuggestion.schema)
        XCTAssertEqual(value(after: "--output-format", in: geminiArgs), "stream-json")
        XCTAssertEqual(value(after: "--approval-mode", in: geminiArgs), "default")
        XCTAssertTrue(geminiArgs.contains { $0.hasPrefix("--prompt=") && $0.contains("Do not use tools.") })

        let geminiOutput = [
            #"{"type":"init","session_id":"s1","model":"gemini-2.5-flash"}"#,
            #"{"type":"message","role":"assistant","content":"{\"prompt\":\"Run ","delta":true}"#,
            #"{"type":"message","role":"assistant","content":"swift test\"}","delta":true}"#,
            #"{"type":"result","status":"success"}"#,
        ].joined(separator: "\n")
        XCTAssertEqual(TextGeneration.geminiAnswer(geminiOutput, schema: NextPromptSuggestion.schema)?["prompt"] as? String, "Run swift test")
    }

    func testRunnerWithAFakePi() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-pi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("pi")
        // Reads the initial prompt command, sends a confirm dialog to verify Nook declines it, then emits the reply and settles.
        try #"""
        #!/bin/sh
        read -r cmd
        printf '%s\n' '{"type":"extension_ui_request","id":"c1","method":"confirm","title":"Run bash?","message":"ls"}'
        read -r reply
        case "$reply" in
          *'"confirmed":false'*)
            printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_end","content":"{\"prompt\":\"Run the test suite\"}"}}'
            printf '%s\n' '{"type":"agent_settled","aborted":false}'
            ;;
        esac
        read -r eof || true
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let answer = await TextGenerationRunner.run(engine: .pi, executable: script.path, environment: [:], prompt: "Predict next",
                                                    schema: NextPromptSuggestion.schema, cwd: folder.path, timeout: 15, effort: "low")
        XCTAssertEqual(answer?["prompt"] as? String, "Run the test suite")
    }

    func testRunnerWithAFakeGemini() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-gemini-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("gemini")
        try """
        #!/bin/sh
        printf '{"type":"init","session_id":"g1","model":"gemini-2.5-flash"}\\n'
        printf '{"type":"message","role":"assistant","content":"Check the build logs","delta":false}\\n'
        printf '{"type":"result","status":"success"}\\n'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let answer = await TextGenerationRunner.run(engine: .gemini, executable: script.path, environment: [:], prompt: "Predict next",
                                                    schema: NextPromptSuggestion.schema, cwd: folder.path, timeout: 15)
        XCTAssertEqual(answer?["prompt"] as? String, "Check the build logs")
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}
