import { describe, expect, it } from "vitest";
import { ChatMediaWarmup, formatMediaDuration, type WarmupClock } from "./chat-media-warmup";

function makeFakeClock(start = 1_000) {
  let now = start;
  let nextId = 1;
  const timers = new Map<number, { at: number; fn: () => void }>();

  const clock: WarmupClock = {
    now: () => now,
    setTimer: (fn, ms) => {
      const id = nextId++;
      timers.set(id, { at: now + ms, fn });
      return id as unknown as ReturnType<typeof setTimeout>;
    },
    clearTimer: (id) => {
      timers.delete(id as unknown as number);
    },
  };

  function advance(ms: number) {
    now += ms;
    for (const [id, entry] of [...timers.entries()]) {
      if (entry.at <= now) {
        timers.delete(id);
        entry.fn();
      }
    }
  }

  return { clock, advance };
}

describe("formatMediaDuration", () => {
  it("formats seconds into compact m:ss and h:mm:ss timestamps", () => {
    expect(formatMediaDuration(0)).toBe("0:00");
    expect(formatMediaDuration(4.4)).toBe("0:04");
    expect(formatMediaDuration(65)).toBe("1:05");
    expect(formatMediaDuration(3723)).toBe("1:02:03");
    expect(formatMediaDuration(null)).toBeNull();
    expect(formatMediaDuration(undefined)).toBeNull();
    expect(formatMediaDuration(-3)).toBeNull();
    expect(formatMediaDuration(Number.NaN)).toBeNull();
  });
});

describe("ChatMediaWarmup", () => {
  it("deduplicates in-flight warmups and respects cooldown", async () => {
    const { clock, advance } = makeFakeClock();
    const calls: string[] = [];
    let release!: () => void;
    const warmup = new ChatMediaWarmup(
      (chat) => {
        calls.push(chat);
        return new Promise<void>((resolve) => {
          release = resolve;
        });
      },
      { cooldownMs: 60_000, clock },
    );

    const first = warmup.warm("alice@s.whatsapp.net");
    const second = warmup.warm("alice@s.whatsapp.net");
    expect(await second).toBe(false);
    expect(calls).toEqual(["alice@s.whatsapp.net"]);

    release();
    expect(await first).toBe(true);

    // Still inside cooldown window.
    advance(30_000);
    expect(await warmup.warm("alice@s.whatsapp.net")).toBe(false);

    // Past cooldown window: warms again.
    advance(31_000);
    const third = warmup.warm("alice@s.whatsapp.net");
    release();
    expect(await third).toBe(true);
    expect(calls).toEqual(["alice@s.whatsapp.net", "alice@s.whatsapp.net"]);
  });

  it("cancels hover warmup if pointer leaves before dwell completes", async () => {
    const { clock, advance } = makeFakeClock();
    const calls: string[] = [];
    const warmup = new ChatMediaWarmup(
      async (chat) => {
        calls.push(chat);
      },
      { hoverDelayMs: 120, clock },
    );

    warmup.scheduleHover("bob@s.whatsapp.net");
    advance(60);
    warmup.cancelHover("bob@s.whatsapp.net");
    advance(200);
    expect(calls).toEqual([]);

    warmup.scheduleHover("bob@s.whatsapp.net");
    advance(120);
    await Promise.resolve();
    expect(calls).toEqual(["bob@s.whatsapp.net"]);
  });

  it("allows retry when a warmup fails", async () => {
    const { clock } = makeFakeClock();
    let attempt = 0;
    const warmup = new ChatMediaWarmup(
      async () => {
        attempt += 1;
        if (attempt === 1) throw new Error("network");
      },
      { cooldownMs: 60_000, clock },
    );

    expect(await warmup.warm("chat-1")).toBe(false);
    expect(await warmup.warm("chat-1")).toBe(true);
    expect(attempt).toBe(2);
  });
});
