import { afterEach, describe, expect, it, vi } from "vitest";
import {
  LoadPacer, SWIPE_BUTTON, SWIPE_COMMIT, SWIPE_FULL, emptyStacks, only, openSession, pop, push, reselect, sameScreen, swipeAxis, swipeOffset,
  swipeRelease, top,
} from "./companion-nav";

describe("back stacks", () => {
  it("pushes on a tab and pops back to where you came from", () => {
    let s = push(emptyStacks(), "home", { kind: "session", id: "a" });
    s = push(s, "home", { kind: "session", id: "b" });
    expect(s.home.map((x) => (x as { id: string }).id)).toEqual(["a", "b"]);
    expect(s.agents).toEqual([]);
    s = pop(s, "home");
    expect(top(s, "home")).toEqual({ kind: "session", id: "a" });
    expect(pop(pop(s, "home"), "home").home).toEqual([]);
  });

  it("goes back to a screen already in the stack instead of opening it twice", () => {
    let s = push(emptyStacks(), "agents", { kind: "session", id: "a" });
    s = push(s, "agents", { kind: "session", id: "b" });
    s = push(s, "agents", { kind: "session", id: "a" });
    expect(s.agents).toEqual([{ kind: "session", id: "a" }]);
  });

  it("never treats two questions to Nook as the same chat", () => {
    expect(sameScreen({ kind: "nook", id: null, ask: "x" }, { kind: "nook", id: null, ask: "x" })).toBe(false);
    expect(sameScreen({ kind: "nook", id: "c" }, { kind: "nook", id: "c" })).toBe(true);
  });

  it("goes back to the list on a tap on the open tab, and scrolls up on its list", () => {
    const s = push(push(emptyStacks(), "chats", { kind: "chat", id: "x" }), "agents", { kind: "session", id: "a" });
    const once = reselect(s, "chats");
    expect(once.scrollTop).toBe(false);
    expect(once.stacks.chats).toEqual([]);
    expect(once.stacks.agents).toHaveLength(1);
    expect(reselect(once.stacks, "chats").scrollTop).toBe(true);
  });

  it("opens a session on top of what is open on Nook and Agents, else on Agents with its list behind it", () => {
    const home = push(emptyStacks(), "home", { kind: "session", id: "a" });
    expect(openSession(home, "home", { kind: "session", id: "b" })).toMatchObject({ tab: "home", stacks: { home: [{ id: "a" }, { id: "b" }] } });
    const agents = push(emptyStacks(), "agents", { kind: "session", id: "a" });
    expect(openSession(agents, "agents", { kind: "session", id: "fork" }).stacks.agents).toHaveLength(2);
    const fromChats = openSession(push(agents, "chats", { kind: "chat", id: "c" }), "chats", { kind: "session", id: "n" });
    expect(fromChats.tab).toBe("agents");
    expect(fromChats.stacks.agents).toEqual([{ kind: "session", id: "n" }]);
    expect(fromChats.stacks.chats).toHaveLength(1);
    expect(openSession(emptyStacks(), "home", { kind: "session", id: "n" }).tab).toBe("agents");
    expect(only(home, "agents", { kind: "settings" }).agents).toEqual([{ kind: "settings" }]);
  });
});

describe("LoadPacer", () => {
  afterEach(() => vi.useRealTimers());

  it("loads at once the first time and when nothing is there yet, then waits for its interval", async () => {
    let now = 0;
    const pacer = new LoadPacer(() => now);
    const load = vi.fn();
    expect(await pacer.run("inbox", 30_000, true, load)).toBe(true);
    now = 10_000;
    expect(await pacer.run("inbox", 30_000, true, load)).toBe(false);
    expect(pacer.wait("inbox", 30_000)).toBe(20_000);
    expect(await pacer.run("inbox", 30_000, false, load)).toBe(true);
    now = 45_000;
    expect(await pacer.run("inbox", 30_000, true, load)).toBe(true);
    expect(load).toHaveBeenCalledTimes(3);
    pacer.reset();
    expect(pacer.wait("inbox", 30_000)).toBe(0);
  });

  it("loops: waits out what is left of the interval when coming back, then keeps the interval", async () => {
    vi.useFakeTimers();
    const pacer = new LoadPacer();
    const load = vi.fn();
    let stop = pacer.loop("home", 60_000, () => true, load);
    await vi.advanceTimersByTimeAsync(0);
    expect(load).toHaveBeenCalledTimes(1);
    stop();
    await vi.advanceTimersByTimeAsync(20_000);
    // Back on screen 20 s later: nothing asked until the minute is up.
    stop = pacer.loop("home", 60_000, () => true, load);
    await vi.advanceTimersByTimeAsync(39_000);
    expect(load).toHaveBeenCalledTimes(1);
    await vi.advanceTimersByTimeAsync(1_000);
    expect(load).toHaveBeenCalledTimes(2);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(load).toHaveBeenCalledTimes(3);
    stop();
    await vi.advanceTimersByTimeAsync(120_000);
    expect(load).toHaveBeenCalledTimes(3);
  });
});

describe("swiping a row", () => {
  it("tells a swipe from a scroll", () => {
    expect(swipeAxis(4, 3)).toBe("pending");
    expect(swipeAxis(30, 6)).toBe("horizontal");
    expect(swipeAxis(-30, 4)).toBe("horizontal");
    expect(swipeAxis(12, 10)).toBe("vertical");
    expect(swipeAxis(2, 40)).toBe("vertical");
  });

  it("slides only where there is an action, rubber-banded past the buttons", () => {
    expect(swipeOffset(50, { right: false, buttons: 2 })).toBe(0);
    expect(swipeOffset(-50, { right: true, buttons: 0 })).toBe(0);
    expect(swipeOffset(500, { right: true, buttons: 0 })).toBe(SWIPE_COMMIT * 1.5);
    expect(swipeOffset(-SWIPE_BUTTON * 2 - 30, { right: true, buttons: 2 })).toBe(-SWIPE_BUTTON * 2 - 10);
    expect(swipeOffset(20, { right: true, buttons: 2, open: true })).toBe(-SWIPE_BUTTON * 2 + 20);
  });

  it("marks read past the threshold to the right and leaves the buttons open to the left", () => {
    expect(swipeRelease(SWIPE_COMMIT, { right: true, buttons: 1 })).toBe("right");
    expect(swipeRelease(SWIPE_COMMIT - 1, { right: true, buttons: 1 })).toBe("close");
    expect(swipeRelease(-60, { right: true, buttons: 1 })).toBe("open");
    expect(swipeRelease(-20, { right: true, buttons: 1 })).toBe("close");
    expect(swipeRelease(-60, { right: true, buttons: 0 })).toBe("close");
    // A full swipe to the left runs the outermost button (Archive), only where the row has one.
    const far = -3 * SWIPE_BUTTON - SWIPE_FULL;
    expect(swipeRelease(far, { right: true, buttons: 3, full: true })).toBe("left");
    expect(swipeRelease(far + 1, { right: true, buttons: 3, full: true })).toBe("open");
    expect(swipeRelease(far, { right: true, buttons: 3 })).toBe("open");
    expect(swipeOffset(far, { right: true, buttons: 3, full: true })).toBe(far);
  });
});
