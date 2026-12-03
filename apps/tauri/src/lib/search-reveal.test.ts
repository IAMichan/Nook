import { describe, expect, it } from "vitest";
import { parseChatSearchHit, resolveSessionSelectionId, shouldPageOlderForReveal } from "./search-reveal";

describe("parseChatSearchHit", () => {
  it("parses standard chat ids and preserves colons inside the chat id", () => {
    expect(parseChatSearchHit("chat:whatsapp:31612345678@s.whatsapp.net")).toEqual({
      app: "whatsapp",
      chatId: "31612345678@s.whatsapp.net",
      key: "whatsapp#31612345678@s.whatsapp.net",
    });
    expect(parseChatSearchHit("chat:whatsapp:acct2:31612345678@s.whatsapp.net")).toEqual({
      app: "whatsapp",
      chatId: "acct2:31612345678@s.whatsapp.net",
      key: "whatsapp#acct2:31612345678@s.whatsapp.net",
    });
    expect(parseChatSearchHit("chat:slack:C123:thread")).toEqual({
      app: "slack",
      chatId: "C123:thread",
      key: "slack#C123:thread",
    });
  });

  it("rejects malformed chat document ids", () => {
    expect(parseChatSearchHit("conversation:1")).toBeNull();
    expect(parseChatSearchHit("chat:")).toBeNull();
    expect(parseChatSearchHit("chat:whatsapp")).toBeNull();
    expect(parseChatSearchHit("chat:whatsapp:")).toBeNull();
    expect(parseChatSearchHit("chat::123")).toBeNull();
  });
});

describe("resolveSessionSelectionId", () => {
  it("keeps run: and past: prefixes and strips generic prefixes", () => {
    expect(resolveSessionSelectionId("run:abc-123")).toBe("run:abc-123");
    expect(resolveSessionSelectionId("past:claude:sess-9")).toBe("past:claude:sess-9");
    expect(resolveSessionSelectionId("session:live-77")).toBe("live-77");
    expect(resolveSessionSelectionId("live-77")).toBe("live-77");
  });
});

describe("shouldPageOlderForReveal", () => {
  it("pages older only while target is missing, older exists, idle, and under max pages", () => {
    expect(
      shouldPageOlderForReveal({
        hasTarget: true,
        foundInList: false,
        hasOlder: true,
        loadingOlder: false,
        pagesLoaded: 0,
      }),
    ).toBe(true);

    expect(
      shouldPageOlderForReveal({
        hasTarget: true,
        foundInList: true,
        hasOlder: true,
        loadingOlder: false,
        pagesLoaded: 0,
      }),
    ).toBe(false);

    expect(
      shouldPageOlderForReveal({
        hasTarget: true,
        foundInList: false,
        hasOlder: true,
        loadingOlder: true,
        pagesLoaded: 1,
      }),
    ).toBe(false);

    expect(
      shouldPageOlderForReveal({
        hasTarget: true,
        foundInList: false,
        hasOlder: false,
        loadingOlder: false,
        pagesLoaded: 1,
      }),
    ).toBe(false);

    expect(
      shouldPageOlderForReveal({
        hasTarget: true,
        foundInList: false,
        hasOlder: true,
        loadingOlder: false,
        pagesLoaded: 6,
      }),
    ).toBe(false);
  });
});
