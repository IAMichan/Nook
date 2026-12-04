// Proposal sentence in the bar (UI-46, `nudgeStrip` in the Mac's NotchRootView): when Think Along has a suggestion
// ("Shall I add this to your calendar?"), the closed bar widens into one line with sparkles, View, and OK with a
// countdown ring. Hovering pauses the countdown; View or clicking the line opens the full proposal card (`BarNudgeCard`).
import { services, serviceEvents, type Nudge } from "./services";
import { Countdown } from "./notice";
import type { BuddyMomentView } from "./buddy.svelte";

/** How long a proposal sentence stays while the pointer is off the bar (seconds). */
export const NUDGE_STRIP_SECONDS = 12;
/** Upper bound even while hovered so a forgotten strip never stays forever (seconds). */
export const NUDGE_STRIP_MAX_SECONDS = 120;

export type MomentClickOutcome = "today" | "agents" | "dismiss" | "ignore";

/**
 * Matches macOS `NotchRootView.momentNotice`: clicking a friendly moment line does what its action says,
 * never surprises the user by starting a breathing exercise, and dismisses moments without an action.
 */
export function momentClickOutcome(moment: Pick<BuddyMomentView, "action"> | null | undefined): MomentClickOutcome {
  if (!moment) return "ignore";
  if (moment.action === "breathe") return "ignore";
  if (moment.action === "today") return "today";
  if (moment.action === "agents") return "agents";
  return "dismiss";
}

export type NudgeAnswer = "yes" | "open" | "no" | "mute" | "later";

class NudgeBar {
  /** The active proactive proposal, or null. */
  nudge = $state<Nudge | null>(null);
  /** What is left of the strip countdown (1..0) for `NoticeOk`, or null when viewing the card. */
  left = $state<number | null>(null);
  /** True while the user expanded the proposal sentence into `BarNudgeCard`. */
  viewing = $state(false);
  /** Pointer is on the bar: pauses the countdown while reading. */
  hovering = false;

  private timer: ReturnType<typeof setInterval> | undefined;
  private started = false;

  start() {
    if (this.started) return;
    this.started = true;
    services
      .nudge()
      .then((n) => {
        if (n) this.show(n);
      })
      .catch(() => {});
    serviceEvents
      .onNudge((n) => {
        if (n) this.show(n);
        else this.clear();
      })
      .catch(() => {});
  }

  show(nudge: Nudge) {
    this.nudge = nudge;
    this.viewing = false;
    this.runCountdown();
  }

  /** Opens the full proposal card and pauses auto-dismiss so the user can review and decide. */
  openCard() {
    if (!this.nudge) return;
    this.viewing = true;
    clearInterval(this.timer);
    this.timer = undefined;
    this.left = null;
  }

  /** OK or timeout: puts the strip away and keeps the proposal in Today (`later`). */
  async dismiss() {
    await this.answer("later");
  }

  async answer(kind: NudgeAnswer) {
    const current = this.nudge;
    this.clear();
    if (!current) return;
    try {
      await services.answerNudge(current.id, kind);
    } catch {
      // Best-effort: the proposal may already have been answered elsewhere (e.g. Today).
    }
  }

  clear() {
    clearInterval(this.timer);
    this.timer = undefined;
    this.nudge = null;
    this.left = null;
    this.viewing = false;
  }

  private runCountdown() {
    clearInterval(this.timer);
    const clock = new Countdown(NUDGE_STRIP_SECONDS, NUDGE_STRIP_MAX_SECONDS);
    const shown = this.nudge;
    let last = performance.now();
    this.left = 1;
    this.timer = setInterval(() => {
      const now = performance.now();
      clock.advance((now - last) / 1000, this.hovering || this.viewing);
      last = now;
      this.left = clock.fraction;
      if (clock.done && this.nudge === shown) {
        void this.dismiss();
      }
    }, 150);
  }
}

export const nudgeBar = new NudgeBar();
