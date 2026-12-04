import { describe, expect, it } from "vitest";
import {
  CHAT_SIDE_APPS,
  EMBEDDED_SPLIT,
  chatSplitWidth,
  filterChatSideApps,
  resolveChatSideApp,
  terminalSplitWidth,
} from "./chat-split";

describe("chatSplitWidth (EmbeddedSplit parity)", () => {
  it("keeps wanted width within bounds when total has plenty of room", () => {
    expect(chatSplitWidth(400, 1200)).toBe(400);
    expect(chatSplitWidth(550, 1200)).toBe(550);
  });

  it("clamps to minimumChat when wanted is smaller", () => {
    expect(chatSplitWidth(120, 1200)).toBe(EMBEDDED_SPLIT.minimumChat);
  });

  it("leaves room for minimumApp plus handle when wanted is too large", () => {
    expect(chatSplitWidth(1100, 1200)).toBe(1200 - EMBEDDED_SPLIT.minimumApp - EMBEDDED_SPLIT.handle);
  });

  it("shrinks proportionally when total cannot hold both minimums", () => {
    const width = chatSplitWidth(400, 500);
    expect(width).toBeLessThan(EMBEDDED_SPLIT.minimumChat);
    expect(width).toBeGreaterThan(0);
    expect(500 - width).toBeGreaterThan(0);
  });

  it("applies only minimumChat before container width is measured", () => {
    expect(chatSplitWidth(400, 0)).toBe(400);
    expect(chatSplitWidth(120, 0)).toBe(EMBEDDED_SPLIT.minimumChat);
  });
});

describe("terminalSplitWidth", () => {
  it("keeps wanted width within terminal and chat minimums", () => {
    expect(terminalSplitWidth(440, 1200)).toBe(440);
    expect(terminalSplitWidth(100, 1200)).toBe(EMBEDDED_SPLIT.minimumTerminal);
    expect(terminalSplitWidth(1000, 1200)).toBe(
      1200 - EMBEDDED_SPLIT.minimumChatForTerminal - EMBEDDED_SPLIT.handle,
    );
  });
});

describe("resolveChatSideApp", () => {
  it("matches catalog apps by id, title, and alias", () => {
    expect(resolveChatSideApp("whatsapp")?.id).toBe("whatsapp");
    expect(resolveChatSideApp("WA")?.id).toBe("whatsapp");
    expect(resolveChatSideApp("Google Calendar")?.id).toBe("calendar");
    expect(resolveChatSideApp("gh")?.id).toBe("github");
    expect(resolveChatSideApp("twitter")?.id).toBe("x");
  });

  it("turns https URLs and bare domains into custom web apps", () => {
    const fromDomain = resolveChatSideApp("docs.rs/tauri");
    expect(fromDomain).toEqual({
      id: "web:docs.rs",
      title: "docs.rs",
      url: "https://docs.rs/tauri",
      symbol: "globe",
    });

    const fromHttps = resolveChatSideApp("https://www.wikipedia.org/wiki/Tauri");
    expect(fromHttps?.id).toBe("web:wikipedia.org");
    expect(fromHttps?.title).toBe("wikipedia.org");
    expect(fromHttps?.url).toBe("https://www.wikipedia.org/wiki/Tauri");
  });

  it("rejects insecure http, non-http schemes, emails, and plain words", () => {
    expect(resolveChatSideApp("http://example.com")).toBeNull();
    expect(resolveChatSideApp("javascript:alert(1)")).toBeNull();
    expect(resolveChatSideApp("user@example.com")).toBeNull();
    expect(resolveChatSideApp("hello world")).toBeNull();
    expect(resolveChatSideApp("")).toBeNull();
  });

  it("filters catalog apps with prefix matches first", () => {
    const results = filterChatSideApps("g");
    expect(results.length).toBeGreaterThan(0);
    expect(results[0].title.toLowerCase().startsWith("g")).toBe(true);
    expect(filterChatSideApps("")).toHaveLength(CHAT_SIDE_APPS.length);
  });
});
