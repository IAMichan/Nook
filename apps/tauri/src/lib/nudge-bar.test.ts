import { describe, expect, it } from "vitest";
import { Countdown } from "./notice";
import { momentClickOutcome, NUDGE_STRIP_MAX_SECONDS, NUDGE_STRIP_SECONDS } from "./nudge-bar.svelte";

describe("UI-46 bar proposal & friendly moments helpers", () => {
  it("routes friendly moment clicks like macOS NotchRootView (never auto-starts breathing)", () => {
    expect(momentClickOutcome({ action: "today" })).toBe("today");
    expect(momentClickOutcome({ action: "agents" })).toBe("agents");
    expect(momentClickOutcome({ action: "breathe" })).toBe("ignore");
    expect(momentClickOutcome({ action: null })).toBe("dismiss");
    expect(momentClickOutcome({ action: undefined })).toBe("dismiss");
    expect(momentClickOutcome(null)).toBe("ignore");
  });

  it("holds proposal strip countdown while hovered and completes within bounds", () => {
    const clock = new Countdown(NUDGE_STRIP_SECONDS, NUDGE_STRIP_MAX_SECONDS);
    clock.advance(5, true);
    expect(clock.fraction).toBe(1);
    expect(clock.done).toBe(false);

    clock.advance(NUDGE_STRIP_SECONDS / 2, false);
    expect(clock.fraction).toBeCloseTo(0.5, 5);
    expect(clock.done).toBe(false);

    clock.advance(NUDGE_STRIP_SECONDS / 2, false);
    expect(clock.fraction).toBe(0);
    expect(clock.done).toBe(true);
  });
});
