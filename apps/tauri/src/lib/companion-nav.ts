// How the Android companion moves between its screens, as the iPhone app does (`RootView`, `TabRouter`, `LoadPacer` in
// apps/ios/NookCompanion): each tab keeps a back stack of its own, so Back always leads where you came from; a tap on
// the open tab goes back to its list, and on its list back to the top; a list that comes back on screen shows what it
// kept and asks the computer again only after its interval. And when a sideways drag on a row in the Chats list counts
// as a swipe. Pure logic, so the views stay small and the rules have tests.
import type { CompanionTab, SessionDigest } from "./companion";

// MARK: Back stacks

/** A screen pushed on a tab, above its list. */
export type Screen =
  | { kind: "session"; id: string; digest?: SessionDigest }
  | { kind: "nook"; id: string | null; ask?: string }
  | { kind: "chat"; id: string }
  | { kind: "pulls"; session?: string }
  | { kind: "settings" };

export type Stacks = Record<CompanionTab, Screen[]>;

export const emptyStacks = (): Stacks => ({ home: [], agents: [], chats: [] });

/** Whether two screens show the same thing (a question to ask Nook makes a new chat, so it never is). */
export function sameScreen(a: Screen, b: Screen): boolean {
  if (a.kind !== b.kind) return false;
  switch (a.kind) {
    case "session": return a.id === (b as typeof a).id;
    case "chat": return a.id === (b as typeof a).id;
    case "nook": return !a.ask && !(b as typeof a).ask && a.id === (b as typeof a).id;
    case "pulls": return a.session === (b as typeof a).session;
    case "settings": return true;
  }
}

/** The top of a tab's stack; null on its list. */
export const top = (stacks: Stacks, tab: CompanionTab): Screen | null => stacks[tab][stacks[tab].length - 1] ?? null;

/** Pushes `screen` on `tab`. A screen already in the stack is gone back to instead of opened twice, so a session that
 * links back to one below it does not grow the stack (the iPhone's `openSession`). */
export function push(stacks: Stacks, tab: CompanionTab, screen: Screen): Stacks {
  const stack = stacks[tab];
  let at = stack.length - 1;
  while (at >= 0 && !sameScreen(stack[at], screen)) at--;
  const next = at >= 0 ? [...stack.slice(0, at), { ...stack[at], ...screen }] : [...stack, screen];
  return { ...stacks, [tab]: next };
}

/** One step back on `tab`; the same stacks when it is on its list. */
export function pop(stacks: Stacks, tab: CompanionTab): Stacks {
  return stacks[tab].length ? { ...stacks, [tab]: stacks[tab].slice(0, -1) } : stacks;
}

/** `tab` opened on `screen` alone, its list behind it. */
export const only = (stacks: Stacks, tab: CompanionTab, screen: Screen): Stacks => ({ ...stacks, [tab]: [screen] });

/** The open tab tapped again, as in every iOS app: back to its list from what was opened there (`stacks` changes), or,
 * already on its list, back to its top (`scrollTop`). */
export function reselect(stacks: Stacks, tab: CompanionTab): { stacks: Stacks; scrollTop: boolean } {
  if (stacks[tab].length) return { stacks: { ...stacks, [tab]: [] }, scrollTop: false };
  return { stacks, scrollTop: true };
}

/** Where a session opens so that Back leads where you came from (the iPhone's `RootView.openSession`): on top of what
 * is open on the Nook or Agents tab (a session from For you, a fork, a related session, one a pull request started),
 * and from anywhere else on the Agents tab with its list behind it (a notification, a shortcut, a shared text). */
export function openSession(stacks: Stacks, tab: CompanionTab, screen: Extract<Screen, { kind: "session" }>): { tab: CompanionTab; stacks: Stacks } {
  if (tab === "agents" || (tab === "home" && stacks.home.length)) return { tab, stacks: push(stacks, tab, screen) };
  return { tab: "agents", stacks: only(stacks, "agents", screen) };
}

// MARK: Pacing loads

/** When a list last asked the computer for something (the iPhone's `LoadPacer`). Kept outside the view, so it outlives a
 * list leaving the screen and coming back (a tab switch, Back): the list then finds what it shows still fresh and does
 * not ask again at once, so nothing reloads or shifts under your thumb. Something not loaded yet (`fresh` false) is
 * asked for at once. */
export class LoadPacer {
  private last = new Map<string, number>();
  constructor(private now: () => number = Date.now) {}

  /** How long until `key` is due again, in milliseconds; 0 when it is due now. */
  wait(key: string, every: number, fresh = true): number {
    const last = this.last.get(key);
    if (!fresh || last === undefined) return 0;
    return Math.max(0, last + every - this.now());
  }

  /** Notes that `key` was just loaded. */
  mark(key: string) {
    this.last.set(key, this.now());
  }

  /** Forgets every key (another computer became active: nothing it shows was loaded from there). */
  reset() {
    this.last.clear();
  }

  /** Runs `load` when `key` is due, and notes it; false when it was still fresh. */
  async run(key: string, every: number, fresh: boolean, load: () => unknown): Promise<boolean> {
    if (this.wait(key, every, fresh) > 0) return false;
    this.mark(key);
    await load();
    return true;
  }

  /** Runs `load` whenever `key` is due, from now until the returned function is called: at once when it is due (or not
   * loaded yet), otherwise once its interval has passed since it last ran, then every `every`. For an `$effect`. */
  loop(key: string, every: number, fresh: () => boolean, load: () => unknown): () => void {
    let timer: ReturnType<typeof setTimeout> | undefined;
    let stopped = false;
    const tick = async () => {
      if (stopped) return;
      const wait = this.wait(key, every, fresh());
      if (wait > 0) {
        timer = setTimeout(tick, wait);
        return;
      }
      this.mark(key);
      await load();
      if (!stopped) timer = setTimeout(tick, every);
    };
    void tick();
    return () => {
      stopped = true;
      clearTimeout(timer);
    };
  }
}

/** The companion's one pacer: every list's loads, by key. */
export const pacer = new LoadPacer();

// MARK: Swiping a row

/** How far a finger moves before a drag counts as a swipe or a scroll. */
export const SWIPE_SLOP = 10;
/** How far a row slides to the right before letting go marks it read or unread. */
export const SWIPE_COMMIT = 80;
/** How far a row slides to the left before letting go leaves its buttons open. */
export const SWIPE_REVEAL = 40;
/** The width of each button a row slides open to the left. */
export const SWIPE_BUTTON = 76;
/** How far past its buttons a row slides to the left before letting go runs the outermost one (a full swipe, as Mail's
 * Archive). */
export const SWIPE_FULL = 72;

/** What a drag is, once the finger moved enough to tell: sideways (a swipe; at least twice as much across as down),
 * up or down (the list scrolls; the swipe never starts), or not yet known. */
export function swipeAxis(dx: number, dy: number): "pending" | "horizontal" | "vertical" {
  if (Math.hypot(dx, dy) < SWIPE_SLOP) return "pending";
  return Math.abs(dx) > Math.abs(dy) * 2 ? "horizontal" : "vertical";
}

/** Where a row sits while it is dragged: to the right only with an action there, to the left at most a little past its
 * buttons, rubber-banded beyond; with `full` the row follows the finger further, for a full swipe. */
export function swipeOffset(dx: number, opts: { right: boolean; buttons: number; open?: boolean; full?: boolean }): number {
  const start = opts.open ? -opts.buttons * SWIPE_BUTTON : 0;
  const x = start + dx;
  const min = -opts.buttons * SWIPE_BUTTON;
  if (x > 0) return opts.right ? Math.min(x, SWIPE_COMMIT * 1.5) : 0;
  if (!opts.buttons) return 0;
  if (opts.full) return x < min - SWIPE_FULL * 2 ? min - SWIPE_FULL * 2 + (x - min + SWIPE_FULL * 2) / 3 : x;
  return x < min ? min + (x - min) / 3 : x;
}

/** What letting go does at `offset`: run the right action, run the outermost left one (`full`, far enough past the
 * buttons), leave the buttons open, or slide back. */
export function swipeRelease(offset: number, opts: { right: boolean; buttons: number; full?: boolean }): "right" | "left" | "open" | "close" {
  if (opts.right && offset >= SWIPE_COMMIT) return "right";
  if (opts.full && opts.buttons && offset <= -opts.buttons * SWIPE_BUTTON - SWIPE_FULL) return "left";
  if (opts.buttons && offset <= -SWIPE_REVEAL) return "open";
  return "close";
}
