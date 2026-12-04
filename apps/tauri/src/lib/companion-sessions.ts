// The Agents tab as on the Mac (`CompanionFeature.agentsTab`, packages/protocol/Sources/CompanionSessions.swift): the
// list's shelves, the session menus in the Mac's order, and several questions answered at once. The same rules as the
// iPhone's (`SessionShelf`, `SessionMenu`, `SessionAnswers`), so both phones show the same.
import type { SessionDigest, SessionQuestion } from "./companion";

/** `done`: finished since you last looked (attention "ready"), the Mac's green "Ready" rows, on the phone only. */
export type SessionShelf = "needsYou" | "pinned" | "working" | "done" | "active" | "snoozed" | "settled";

/** An approval or a question waits, or the session stopped on something only you can resolve. */
export function needsYou(s: SessionDigest): boolean {
  return s.items.length > 0 || ["approval", "input", "failed", "limited"].includes(s.attention);
}

/** The shelf of a session, as the Mac's `InboxLayout.sections`: what needs you never folds away. */
export function sessionShelf(s: SessionDigest, showWorking: boolean, now = Date.now() / 1000): SessionShelf {
  if (needsYou(s)) return "needsYou";
  if (s.pinned) return "pinned";
  if (s.settled) return "settled";
  if (s.snoozedUntil && s.snoozedUntil > now) return "snoozed";
  if (showWorking && s.attention === "working") return "working";
  return "active";
}

/** The shelf in the phone's Agents list (`SessionShelf.onPhone`): what needs you, then every session at work (also a
 * pinned, settled or snoozed one), then what finished since you last looked (until you open, read or settle it), then
 * the Mac's shelves for the rest. */
export function phoneShelf(s: SessionDigest, now = Date.now() / 1000): SessionShelf {
  if (needsYou(s)) return "needsYou";
  if (s.attention === "working") return "working";
  if (s.attention === "ready" && !s.settled) return "done";
  return sessionShelf(s, false, now);
}

/** The sessions per shelf as the phone shows them, newest first within each. */
export function placeOnPhone(sessions: SessionDigest[], now = Date.now() / 1000): Record<SessionShelf, SessionDigest[]> {
  const shelves: Record<SessionShelf, SessionDigest[]> = { needsYou: [], pinned: [], working: [], done: [], active: [], snoozed: [], settled: [] };
  for (const s of [...sessions].sort((a, b) => b.updated - a.updated)) shelves[phoneShelf(s, now)].push(s);
  return shelves;
}

/** The sessions per shelf, newest first within each. */
export function placeSessions(sessions: SessionDigest[], showWorking: boolean, now = Date.now() / 1000): Record<SessionShelf, SessionDigest[]> {
  const shelves: Record<SessionShelf, SessionDigest[]> = { needsYou: [], pinned: [], working: [], done: [], active: [], snoozed: [], settled: [] };
  for (const s of [...sessions].sort((a, b) => b.updated - a.updated)) shelves[sessionShelf(s, showWorking, now)].push(s);
  return shelves;
}

/** The Agents list as the Mac's sidebar holds it, from the place the Mac gives each session (`MacListLanes` on the
 * iPhone), laid out so the phone reads at a glance what works and what is done: Working (every session at work that
 * needs nothing from you, also a pinned one and one the Mac keeps in Active), Waiting on you, Pinned, Done (the rest of
 * the Mac's Active: finished and not settled yet; under its projects when the Mac groups by project), Snoozed and
 * Settled, each in the Mac's order. A session the Mac's list does not hold waits on top when it needs you, else goes
 * at the end of Done. Null when the Mac sent no places (an older Mac). */
export interface MacListLanes { working: SessionDigest[]; waiting: SessionDigest[]; pinned: SessionDigest[]; active: SessionDigest[]; snoozed: SessionDigest[]; settled: SessionDigest[]; grouped: boolean }
export function macListLanes(sessions: SessionDigest[]): MacListLanes | null {
  if (!sessions.some((s) => s.place)) return null;
  const lanes: MacListLanes = { working: [], waiting: [], pinned: [], active: [], snoozed: [], settled: [], grouped: false };
  const unplaced: SessionDigest[] = [];
  const ranked = [...sessions].sort((a, b) => (a.place?.rank ?? Infinity) - (b.place?.rank ?? Infinity) || b.updated - a.updated);
  for (const s of ranked) {
    if (!s.place) { (needsYou(s) ? lanes.waiting : unplaced).push(s); continue; }
    if (s.place.grouped) lanes.grouped = true;
    const shelf = s.place.shelf;
    const busy = !needsYou(s) && s.attention === "working";
    if (shelf === "pinned") (busy ? lanes.working : lanes.pinned).push(s);
    else if (shelf === "working") lanes.working.push(s);
    else if (shelf === "snoozed") lanes.snoozed.push(s);
    else if (shelf === "settled") lanes.settled.push(s);
    else (needsYou(s) ? lanes.waiting : busy ? lanes.working : lanes.active).push(s);
  }
  lanes.active.push(...unplaced);
  return lanes;
}

/** The sessions under their project, a project where its first session is (`ProjectGroups.group` on the iPhone). */
export function projectGroups(sessions: SessionDigest[]): { folder: string; sessions: SessionDigest[] }[] {
  const groups = new Map<string, SessionDigest[]>();
  for (const s of sessions) {
    const key = (s.project ?? s.folder).trim();
    groups.set(key, [...(groups.get(key) ?? []), s]);
  }
  return [...groups].map(([folder, list]) => ({ folder, sessions: list }));
}

/** "copy" stands for the Copy rows (path, branch, id); "snooze" for the snooze moments. */
export type MenuEntry = string;

/** A row's long press, as the Mac's row menu: sections of actions, in its order (`SessionMenu.row`). */
export const ROW_MENU: MenuEntry[][] = [
  ["rename", "pin", "unpin", "settle", "reopen", "snooze"],
  ["fork", "restartAgent", "markRead", "markUnread", "mainThreadOn", "mainThreadOff"],
  ["copy"],
  ["archive", "delete", "end"],
];

/** The session's own header, as the Mac's (`SessionMenu.header`). */
export const HEADER_MENU: MenuEntry[][] = [
  ["retry", "settle", "reopen"],
  ["rename", "regenerateTitle", "fork", "restartAgent", "mainThreadOn", "mainThreadOff"],
  ["pin", "unpin", "snooze", "markRead", "markUnread", "copy"],
  ["archive", "delete", "end"],
];

/** A session row's swipes (`SessionSwipeRule` on the iPhone), the Mac's row buttons under the pointer: to the left
 * Settle or Reopen (the full swipe), Pin or Unpin, Snooze or wake, outermost first; without any of them (an older Mac,
 * an agent outside Nook) Archive or End. */
export function sessionSwipesLeft(offered: string[] | undefined): string[] {
  const set = new Set(offered ?? []);
  const pick = (names: string[]) => names.find((n) => set.has(n));
  const mac = [pick(["settle", "reopen"]), pick(["unpin", "pin"]), pick(["unsnooze", "snoozeHour"])].filter((n): n is string => !!n);
  return mac.length ? mac : [pick(["archive"]), pick(["end"])].filter((n): n is string => !!n);
}

/** To the right: read when it reads as done, else unread; null when neither is offered. */
export function sessionSwipeRight(offered: string[] | undefined): string | null {
  const set = new Set(offered ?? []);
  return set.has("markRead") ? "markRead" : set.has("markUnread") ? "markUnread" : null;
}

/** Whether a full swipe may run the action by itself: never Pin or Snooze. */
export function fullSwipes(action: string | undefined): boolean {
  return !!action && ["settle", "reopen", "archive", "end"].includes(action);
}

/** The entries of `layout` the session offers, sections without any left out. */
export function menuEntries(layout: MenuEntry[][], offered: string[] | undefined): MenuEntry[][] {
  const set = new Set(offered ?? []);
  const has = (e: MenuEntry) => e === "copy" || (e === "snooze" ? set.has("snoozeHour") || set.has("unsnooze") : set.has(e));
  return layout.map((section) => section.filter(has)).filter((section) => section.length);
}

/** The answers as the Mac takes them: one entry per question, options or (where it takes them) your own words, a single
 * answer where only one may be picked; null when one is missing or not allowed. */
export function validAnswers(answers: Record<string, string[]>, questions: SessionQuestion[]): Record<string, string[]> | null {
  if (!questions.length) return null;
  const out: Record<string, string[]> = {};
  for (const q of questions) {
    const picked = (answers[q.id] ?? []).map((a) => a.trim()).filter(Boolean);
    if (!picked.length || new Set(picked).size !== picked.length) return null;
    if (!q.multiSelect && picked.length > 1) return null;
    if (picked.some((a) => !q.options.includes(a) && !q.allowsOther)) return null;
    out[q.id] = picked;
  }
  return out;
}

/** Picks or unpicks an option: toggled where several count, the only answer otherwise. */
export function toggleAnswer(option: string, picked: string[], multiSelect: boolean): string[] {
  if (!multiSelect) return [option];
  return picked.includes(option) ? picked.filter((p) => p !== option) : [...picked, option];
}
