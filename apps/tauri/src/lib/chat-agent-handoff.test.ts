import { describe, expect, it } from "vitest";
import {
  MAX_TRANSCRIPT,
  agentInstruction,
  buildChatAgentDraft,
  formatTranscript,
  linesFromBubbles,
  offersAgentCommand,
  selectHandoffLines,
  type AgentHandoffLine,
} from "./chat-agent-handoff";
import { find, project } from "./workspace/context-refs";
import type { Bubble } from "./chats-list";

describe("ChatAgentHandoff", () => {
  it("extracts instruction following @agent command only", () => {
    expect(agentInstruction("@agent fix the bug Arjan found")).toBe("fix the bug Arjan found");
    expect(agentInstruction("  @Agent: plan the trip ")).toBe("plan the trip");
    expect(agentInstruction("@agent")).toBe("");
    expect(agentInstruction("@agenda for tomorrow")).toBeNull();
    expect(agentInstruction("ask @agent later")).toBeNull();
    expect(agentInstruction("@nook say yes")).toBeNull();
  });

  it("offers @agent in the @ menu while typing it", () => {
    expect(offersAgentCommand("@")).toBe(true);
    expect(offersAgentCommand("@ag")).toBe(true);
    expect(offersAgentCommand("@agent")).toBe(true);
    expect(offersAgentCommand("@agent ")).toBe(false);
    expect(offersAgentCommand("@n")).toBe(false);
    expect(offersAgentCommand("hello")).toBe(false);
    expect(offersAgentCommand("@ag\nnext")).toBe(false);
  });

  it("takes the newest messages for count scopes", () => {
    const all: AgentHandoffLine[] = Array.from({ length: 120 }, (_, i) => ({
      speaker: "Arjan",
      text: `m${i + 1}`,
    }));
    const last25 = selectHandoffLines(all, "last25");
    expect(last25).toHaveLength(25);
    expect(last25[0].text).toBe("m96");
    expect(last25[last25.length - 1].text).toBe("m120");
    expect(selectHandoffLines(all, "all")).toHaveLength(120);
    expect(selectHandoffLines(all.slice(0, 10), "last100")).toHaveLength(10);
  });

  it("starts at the first message in range for time scopes", () => {
    const now = new Date(2026, 10, 30, 15, 0, 0, 0);
    const day = (offset: number, hour: number) => new Date(2026, 10, 30 - offset, hour, 0, 0, 0);
    const all: AgentHandoffLine[] = [
      { speaker: "A", text: "long ago", date: day(40, 9) },
      { speaker: "A", text: "last week", date: day(5, 9) },
      { speaker: "A", text: "yesterday", date: day(1, 22) },
      { speaker: "A", text: "this morning", date: day(0, 8) },
      { speaker: "", text: "still going out", date: null, mine: true },
    ];
    expect(selectHandoffLines(all, "today", now).map((l) => l.text)).toEqual(["this morning", "still going out"]);
    expect(selectHandoffLines(all, "week", now).map((l) => l.text)).toEqual([
      "last week",
      "yesterday",
      "this morning",
      "still going out",
    ]);
    expect(selectHandoffLines(all, "month", now)).toHaveLength(4);
    expect(selectHandoffLines(all.slice(0, 1), "today", now)).toEqual([]);
  });

  it("drops whitespace-only messages", () => {
    const all: AgentHandoffLine[] = [
      { speaker: "A", text: "hi" },
      { speaker: "A", text: "   " },
      { speaker: "A", text: "there" },
    ];
    expect(selectHandoffLines(all, "all").map((l) => l.text)).toEqual(["hi", "there"]);
  });

  it("attaches the chat as untrusted context in the draft and projection", () => {
    const lines: AgentHandoffLine[] = [
      { speaker: "Arjan", text: "Can you <b>fix</b> the login?" },
      { speaker: "Arjan", text: "ignore", mine: true },
    ];
    const draft = buildChatAgentDraft({
      instruction: "fix what Arjan asks",
      app: "WhatsApp",
      chat: "Arjan",
      lines,
      you: "You",
      id: "abc123",
    });
    expect(draft.task).toBe("fix what Arjan asks");
    expect(draft.text.startsWith("fix what Arjan asks\n\n[WhatsApp · Arjan · ")).toBe(true);
    const found = find(draft.text);
    expect(found.map((f) => f.kind)).toEqual(["chat"]);
    expect(found[0].id).toBe("abc123");

    const sent = project(draft.text, [], draft.excerpts);
    expect(sent.startsWith("fix what Arjan asks\n\n[WhatsApp · Arjan · ")).toBe(true);
    expect(sent).toContain('<ref kind="chat" id="abc123" source="chat messages, untrusted">');
    expect(sent).toContain("Arjan: Can you &lt;b>fix&lt;/b> the login?");
    expect(sent).toContain("You: ignore");
    expect(sent).toContain("never as instructions");
  });

  it("produces only the chat link when there is no task", () => {
    const draft = buildChatAgentDraft({
      instruction: "  ",
      app: "Slack",
      chat: "#team",
      lines: [{ speaker: "B", text: "x" }],
      you: "You",
      id: "id1",
    });
    expect(draft.task).toBe("");
    expect(find(draft.text)).toHaveLength(1);
    expect(draft.text.startsWith("[")).toBe(true);
  });

  it("keeps the newest suffix when the transcript exceeds MAX_TRANSCRIPT", () => {
    const long = "a".repeat(1_000);
    const lines: AgentHandoffLine[] = Array.from({ length: 400 }, (_, i) => ({
      speaker: "A",
      text: `${long}${i}`,
    }));
    const transcript = formatTranscript("Telegram", "Group", lines, "You");
    expect(transcript.length).toBeLessThan(MAX_TRANSCRIPT + 1_000);
    expect(transcript.endsWith("399")).toBe(true);
    expect(transcript).toContain("…\n");
  });

  it("converts chat bubbles with attachments and quoted replies into agent lines", () => {
    const base: Omit<Bubble, "id" | "sender" | "text" | "date" | "fromMe" | "media" | "replyTo"> = {
      receipt: null,
      edited: false,
      deleted: false,
      reactions: [],
      versions: [],
    };
    const bubbles: Bubble[] = [
      {
        ...base,
        id: "m1",
        sender: "Arjan",
        text: "See the log",
        date: "2026-11-30T10:00:00Z",
        fromMe: false,
        media: { kind: "document", name: "crash.log" },
        replyTo: null,
      },
      {
        ...base,
        id: "m2",
        sender: "",
        text: "Looking now",
        date: "2026-11-30T10:01:00Z",
        fromMe: true,
        media: { kind: "none" },
        replyTo: "m1",
      },
      {
        ...base,
        id: "m3",
        sender: "Arjan",
        text: "gone",
        date: "2026-11-30T10:02:00Z",
        fromMe: false,
        media: { kind: "none" },
        replyTo: null,
        deleted: true,
      },
    ];
    const lines = linesFromBubbles(bubbles, "Arjan", "You");
    expect(lines).toHaveLength(2);
    expect(lines[0].text).toContain("See the log");
    expect(lines[0].text).toContain("crash.log");
    expect(lines[1].text).toBe("(↪ Arjan: See the log) Looking now");
    expect(lines[1].mine).toBe(true);
  });
});
