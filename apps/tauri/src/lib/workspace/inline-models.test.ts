import { describe, expect, it } from "vitest";
import {
  acceptInlineName,
  inlineNameCandidates,
  matchInlineName,
  matchModelMentions,
  modelCandidates,
  modelMentionRef,
  type ModelCandidate,
} from "./inline-models";
import { compose, project } from "./context-refs";

const models: ModelCandidate[] = [
  { agent: "claude", agentName: "Claude Code", model: "opus-4-7", name: "Claude Opus 4.7" },
  { agent: "claude", agentName: "Claude Code", model: "sonnet-5", name: "Claude Sonnet 5" },
  { agent: "codex", agentName: "Codex", model: "gpt-6-sol", name: "GPT-6 Sol" },
  { agent: "codex", agentName: "Codex", model: "gpt-5.3-codex-spark", name: "GPT-5.3 Codex Spark" },
  // Duplicate model name under a second agent: first agent keeps it for inline completion.
  { agent: "cursor", agentName: "Cursor", model: "opus", name: "Claude Opus 4.7" },
];

describe("inline-models & ModelMention (AG-91)", () => {
  const candidates = inlineNameCandidates(models);
  const match = (text: string, caret = text.length) => matchInlineName(text, caret, candidates);

  it("matches a word of a model name from the third letter", () => {
    expect(match("op")).toBeNull();
    const found = match("have opu");
    expect(found?.remainder).toBe("s 4.7");
    expect(found?.typed).toBe("opu");
    expect(found?.start).toBe(5);
    expect(found?.candidate.ref.id).toBe("claude/opus-4-7");
    expect(match("Clau")?.remainder).toBe("de Opus 4.7");
    expect(match("SONN")?.remainder).toBe("et 5");
  });

  it("prefers the longest run of words", () => {
    const found = match("ask gpt-6 s");
    expect(found?.typed).toBe("gpt-6 s");
    expect(found?.remainder).toBe("ol");
    expect(match("use codex sp")?.remainder).toBe("ark");
  });

  it("shows the full name in brackets when typed to the end from mid-name", () => {
    expect(match("try opus 4.7")?.remainder).toBe(" (Claude Opus 4.7)");
    expect(match("Claude Sonnet 5")).toBeNull();
  });

  it("only matches at the end of a word and outside /, @, #, $ lists", () => {
    expect(match("opu ")).toBeNull();
    expect(match("opux")).toBeNull();
    expect(match("opus later", 3)).toBeNull();
    expect(match("opu later", 3)?.remainder).toBe("s 4.7");
    expect(match("@opu")).toBeNull();
    expect(match("/sonn")).toBeNull();
    expect(match("$sonn")).toBeNull();
    expect(match("#sonn")).toBeNull();
    expect(match("123")).toBeNull();
    expect(match("first line\n(sonn")?.typed).toBe("sonn");
  });

  it("accepts an inline model name into an @ mention token and model ContextRef", () => {
    const text = "have opu do it";
    const found = match(text, 8)!;
    expect(found).not.toBeNull();
    const accepted = acceptInlineName(found, text)!;
    expect(accepted.ref).toEqual(modelMentionRef(models[0]));
    expect(accepted.text).toBe("have @Claude Opus 4.7 · Claude Code do it");
    expect(accepted.caret).toBe("have @Claude Opus 4.7 · Claude Code ".length);

    // End-to-end projection through ContextRefs:
    const projected = project(compose(accepted.text, [], [accepted.ref]));
    expect(projected).toContain("[model: Claude Opus 4.7 · Claude Code]");
    expect(projected).toContain('<ref kind="model" id="claude/opus-4-7"/>');

    // Stale match when text changed is ignored:
    expect(acceptInlineName(found, "something else entirely")).toBeNull();
  });

  it("dedupes inline names by lowercased name and filters @ model mentions", () => {
    expect(candidates.map((c) => c.label)).toEqual([
      "Claude Opus 4.7",
      "Claude Sonnet 5",
      "GPT-6 Sol",
      "GPT-5.3 Codex Spark",
    ]);

    expect(matchModelMentions("", models)).toEqual([]);
    expect(matchModelMentions("opus", models).map((m) => m.agent)).toEqual(["claude", "cursor"]);
    expect(matchModelMentions("opus:cursor", models).map((m) => m.agent)).toEqual(["cursor"]);
    expect(matchModelMentions("gpt-5", models).map((m) => m.model)).toEqual(["gpt-5.3-codex-spark"]);
  });

  it("builds candidates only from supported, executable, non-ACP providers", () => {
    const list = modelCandidates(
      [
        { provider: "claude", name: "Claude Code", supported: true, executable: "/usr/bin/claude" },
        { provider: "acp", name: "Custom", supported: true, executable: "/usr/bin/custom" },
        { provider: "codex", name: "Codex", supported: true, executable: null },
      ],
      {
        claude: [{ id: "m", name: "M", current: true, isNew: false, aliases: [], default: true }],
        acp: [{ id: "a", name: "A", current: true, isNew: false, aliases: [], default: false }],
        codex: [{ id: "c", name: "C", current: true, isNew: false, aliases: [], default: false }],
      },
    );
    expect(list).toEqual([{ agent: "claude", agentName: "Claude Code", model: "m", name: "M" }]);
  });
});
