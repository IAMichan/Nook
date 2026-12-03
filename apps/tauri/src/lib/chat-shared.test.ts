import { describe, expect, it } from "vitest";
import type { Bubble } from "./chats-list";
import { buildSharedItems, extractLinks, groupByMonth, isVideoUrl, mergeProfile, shortLink, whatsappPhoneFromId } from "./chat-shared";

function bubble(partial: Partial<Bubble> & { id: string }): Bubble {
  return {
    sender: "Anna",
    text: "",
    media: { kind: "none" },
    date: "2026-11-20T10:00:00Z",
    fromMe: false,
    receipt: null,
    edited: false,
    deleted: false,
    replyTo: null,
    reactions: [],
    versions: [],
    ...partial,
  };
}

describe("chat-shared", () => {
  it("extracts unique links in order and normalizes bare domains", () => {
    const text = "Check https://nook.app/docs, www.example.com/a?x=1. Also mail anna@example.com and nook.app/docs again.";
    expect(extractLinks(text)).toEqual([
      "https://nook.app/docs",
      "https://www.example.com/a?x=1",
    ]);
  });

  it("classifies media, links, and docs newest-first while skipping deleted, notices, stickers and voice notes", () => {
    const items = buildSharedItems([
      bubble({ id: "1", date: "2026-10-01T10:00:00Z", media: { kind: "image" } }),
      bubble({ id: "2", date: "2026-11-10T10:00:00Z", media: { kind: "video" }, text: "See https://youtu.be/abc" }),
      bubble({ id: "2", date: "2026-11-10T10:00:00Z", media: { kind: "video" } }), // duplicate
      bubble({ id: "3", date: "2026-11-12T10:00:00Z", media: { kind: "image", name: "party.gif" } }),
      bubble({ id: "4", date: "2026-11-15T10:00:00Z", media: { kind: "document", name: "plan.pdf" } }),
      bubble({ id: "5", date: "2026-11-14T10:00:00Z", media: { kind: "audio", name: "song.mp3" } }),
      bubble({ id: "6", date: "2026-11-16T10:00:00Z", media: { kind: "sticker" } }),
      bubble({ id: "7", date: "2026-11-17T10:00:00Z", media: { kind: "voice" } }),
      bubble({ id: "8", date: "2026-11-18T10:00:00Z", media: { kind: "image" }, deleted: true }),
      bubble({ id: "9", date: "2026-11-19T10:00:00Z", text: "https://ignored.example", groupChange: { kind: "renamed", text: "New" } }),
    ]);

    expect(items.media.map((m) => [m.id, m.kind])).toEqual([
      ["3", "gif"],
      ["2", "video"],
      ["1", "image"],
    ]);
    expect(items.docs.map((d) => [d.id, d.kind])).toEqual([
      ["4", "document"],
      ["5", "audio"],
    ]);
    expect(items.links.map((l) => l.url)).toEqual(["https://youtu.be/abc"]);
    expect(items.count).toBe(6);
  });

  it("groups items into this month, earlier this year, and prior years", () => {
    const now = new Date("2026-11-25T12:00:00Z");
    const rows = [
      { id: "a", date: new Date("2026-11-20T10:00:00Z") },
      { id: "b", date: new Date("2026-11-02T10:00:00Z") },
      { id: "c", date: new Date("2026-10-15T10:00:00Z") },
      { id: "d", date: new Date("2025-10-05T10:00:00Z") },
    ];
    const groups = groupByMonth(rows, (r) => r.date, now, "This month", "en-GB");
    expect(groups.map((g) => g.title)).toEqual(["This month", "October", "October 2025"]);
    expect(groups[0].items.map((r) => r.id)).toEqual(["a", "b"]);
  });

  it("formats short links, detects video pages, derives WhatsApp phone numbers and merges profiles", () => {
    expect(shortLink("https://www.nook.app/docs/")).toBe("nook.app/docs");
    expect(isVideoUrl("https://www.youtube.com/watch?v=123")).toBe(true);
    expect(isVideoUrl("https://nook.app")).toBe(false);

    expect(whatsappPhoneFromId("31612345678@s.whatsapp.net")).toBe("+31612345678");
    expect(whatsappPhoneFromId("120363000000000001@g.us")).toBeNull();
    expect(whatsappPhoneFromId("98765432109876@lid")).toBeNull();

    const merged = mergeProfile(
      { about: "Updated", website: "https://example.com" },
      { about: "Old", business: "Studio", phone: "+31612345678" },
    );
    expect(merged).toEqual({
      about: "Updated",
      business: "Studio",
      phone: "+31612345678",
      website: "https://example.com",
    });
  });
});
