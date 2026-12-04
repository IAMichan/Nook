// What was shared in a chat (`ChatSharedItems` on the Mac): its photos, videos and GIFs (media), web links in its
// messages (links), and documents and audio files (docs), newest first, grouped by month. Pure TypeScript so every
// chat app shares the exact same logic and tests run without Tauri.
import type { Bubble } from "./chats-list";
import type { ChatProfile } from "./connectors";

export type SharedSection = "media" | "links" | "docs";
export type SharedFileKind = "image" | "video" | "gif" | "document" | "audio";

export interface SharedFile {
  id: string;
  message: Bubble;
  date: Date;
  kind: SharedFileKind;
}

export interface SharedLink {
  id: string;
  message: Bubble;
  url: string;
  date: Date;
}

export interface SharedItems {
  media: SharedFile[];
  links: SharedLink[];
  docs: SharedFile[];
  count: number;
}

export interface MonthGroup<T> {
  title: string;
  items: T[];
}

const URL_RE = /\b(?:https?:\/\/[^\s<>()]+|www\.[^\s<>()]+|(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?:com|org|net|io|dev|app|nl|de|fr|es|uk|eu|ai|co|me|tv|gg|be|ch|at|se|no|dk|fi|it|pl|pt|ca|au|jp|us|info|biz|xyz|tech|design|cloud|page|link|site|store|shop|news|gov|edu)(?:\/[^\s<>()]*)?)/gi;

const VIDEO_HOSTS = ["youtube.com", "youtu.be", "vimeo.com", "tiktok.com", "twitch.tv", "loom.com", "dailymotion.com"];

function trimUrlEnd(raw: string): string {
  let out = raw.trim();
  while (out.length > 0 && /[.,;:!?'")\]}>]/.test(out[out.length - 1])) {
    if (out[out.length - 1] === ")" && (out.match(/\(/g)?.length ?? 0) >= (out.match(/\)/g)?.length ?? 0)) {
      break;
    }
    out = out.slice(0, -1);
  }
  return out;
}

/** Web links in a message's text, in order, each once (`ChatSharedItems.links(in:)`). */
export function extractLinks(text: string): string[] {
  if (!text) return [];
  const found: string[] = [];
  const seen = new Set<string>();
  URL_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = URL_RE.exec(text)) !== null) {
    // Skip email addresses like anna@example.com.
    const before = match.index > 0 ? text[match.index - 1] : "";
    if (before === "@") continue;
    const cleaned = trimUrlEnd(match[0]);
    if (!cleaned) continue;
    const full = /^https?:\/\//i.test(cleaned) ? cleaned : `https://${cleaned}`;
    try {
      const parsed = new URL(full);
      if (!parsed.hostname || !parsed.hostname.includes(".")) continue;
      const href = parsed.href;
      if (!seen.has(href)) {
        seen.add(href);
        found.push(href);
      }
    } catch {
      // Ignore malformed URL candidates.
    }
  }
  return found;
}

function classifyMedia(bubble: Bubble): SharedFileKind | null {
  const kind = bubble.media?.kind;
  if (!kind || kind === "none" || kind === "sticker" || kind === "voice" || kind === "location" || kind === "contact" || kind === "other") {
    return null;
  }
  const name = (bubble.media.name ?? "").toLowerCase();
  if (kind === "image" && name.endsWith(".gif")) return "gif";
  if (kind === "video" && name.endsWith(".gif")) return "gif";
  return kind;
}

function safeDate(iso: string): Date {
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? new Date(0) : d;
}

/** What was shared in `bubbles` (any order; duplicate message IDs count once), newest first. */
export function buildSharedItems(bubbles: Bubble[]): SharedItems {
  const sorted = [...bubbles].sort((a, b) => safeDate(b.date).getTime() - safeDate(a.date).getTime());
  const seen = new Set<string>();
  const media: SharedFile[] = [];
  const links: SharedLink[] = [];
  const docs: SharedFile[] = [];

  for (const message of sorted) {
    if (seen.has(message.id)) continue;
    seen.add(message.id);
    if (message.deleted || message.membership || message.groupChange) continue;

    const date = safeDate(message.date);
    const kind = classifyMedia(message);
    if (kind === "image" || kind === "video" || kind === "gif") {
      media.push({ id: message.id, message, date, kind });
    } else if (kind === "document" || kind === "audio") {
      docs.push({ id: message.id, message, date, kind });
    }

    for (const url of extractLinks(message.text)) {
      links.push({ id: `${message.id}|${url}`, message, url, date });
    }
  }

  return { media, links, docs, count: media.length + links.length + docs.length };
}

function capitalize(text: string): string {
  return text ? text.charAt(0).toUpperCase() + text.slice(1) : text;
}

/** Items grouped by month, newest first: "This month", then month name ("October"), with year when older ("October 2025"). */
export function groupByMonth<T>(
  items: T[],
  getDate: (item: T) => Date,
  now: Date,
  thisMonthLabel: string,
  loc: string,
): MonthGroup<T>[] {
  const groups: { key: string; title: string; items: T[] }[] = [];
  const nowYear = now.getFullYear();
  const nowMonth = now.getMonth();
  const sameYearFmt = new Intl.DateTimeFormat(loc, { month: "long" });
  const withYearFmt = new Intl.DateTimeFormat(loc, { month: "long", year: "numeric" });

  for (const item of items) {
    const d = getDate(item);
    const y = d.getFullYear();
    const m = d.getMonth();
    const key = `${y}-${m}`;
    const last = groups[groups.length - 1];
    if (last && last.key === key) {
      last.items.push(item);
      continue;
    }
    const title = y === nowYear && m === nowMonth
      ? thisMonthLabel
      : capitalize((y === nowYear ? sameYearFmt : withYearFmt).format(d));
    groups.push({ key, title, items: [item] });
  }

  return groups.map(({ title, items: list }) => ({ title, items: list }));
}

/** Short display form of a URL (`ChatFormat.shortLink`): drops scheme, leading `www.`, and trailing `/`. */
export function shortLink(url: string): string {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.replace(/^www\./i, "");
    const rest = `${parsed.pathname}${parsed.search}`.replace(/\/$/, "");
    return rest ? `${host}${rest}` : host;
  } catch {
    return url.replace(/^https?:\/\/(?:www\.)?/i, "").replace(/\/$/, "");
  }
}

/** True when a URL points to a well-known video page (`ChatFormat.isVideoPage`). */
export function isVideoUrl(url: string): boolean {
  try {
    const host = new URL(url).hostname.replace(/^www\./i, "").toLowerCase();
    return VIDEO_HOSTS.some((v) => host === v || host.endsWith(`.${v}`));
  } catch {
    return false;
  }
}

/** Derives a `+digits` phone number from a WhatsApp private JID (`31612345678@s.whatsapp.net`) when profile.phone is absent. */
export function whatsappPhoneFromId(id: string): string | null {
  const trimmed = id.trim();
  if (!trimmed || trimmed.endsWith("@g.us") || trimmed.endsWith("@newsletter") || trimmed.endsWith("@broadcast") || trimmed.endsWith("@lid")) {
    return null;
  }
  const user = trimmed.split("@")[0]?.split(":")[0] ?? "";
  if (!/^\d{7,15}$/.test(user)) return null;
  return `+${user}`;
}

/** Merges a freshly fetched profile over an existing profile, preserving known fields not repeated in the newer read. */
export function mergeProfile(live?: ChatProfile | null, base?: ChatProfile | null): ChatProfile | undefined {
  if (!live && !base) return undefined;
  if (!live) return base ?? undefined;
  if (!base) return live;
  const merged: ChatProfile = { ...base };
  for (const [k, v] of Object.entries(live) as [keyof ChatProfile, unknown][]) {
    if (v !== undefined && v !== null && v !== "") {
      (merged as Record<string, unknown>)[k] = v;
    }
  }
  if (base.bot || live.bot) merged.bot = true;
  return merged;
}
