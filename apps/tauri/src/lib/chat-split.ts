// Layout math and curated app catalog for the split view beside the Nook chat (the Mac's `EmbeddedSplit`,
// `EmbeddedAppCatalog` and `NookTab` split view): an app, Nook's browser or a terminal sits beside the conversation
// with a draggable divider and remembered widths. Pure, so the math and app lookup are tested directly.

import { LAYOUT, panelWidth } from "./panel-resize";

/// An app that can open in the pane beside the chat.
export interface ChatSideApp {
  id: string;
  title: string;
  url: string;
  /** Lucide icon name in `src/lib/lucide.ts`. */
  symbol: string;
  aliases?: string[];
}

export type ChatSideKind = "app" | "browser" | "terminal";

/// The Mac's `EmbeddedSplit` dimensions for an app or Nook's browser beside the chat, plus the terminal split sizes.
export const EMBEDDED_SPLIT = {
  defaultChatWidth: 400,
  minimumChat: 300,
  minimumApp: 380,
  handle: LAYOUT.handle,
  defaultTerminalWidth: LAYOUT.split,
  minimumTerminal: LAYOUT.minimumPanel,
  minimumChatForTerminal: LAYOUT.minimumConversation,
} as const;

export const CHAT_WIDTH_KEY = "nook.embeddedApp.chatWidth";
export const TERMINAL_WIDTH_KEY = "nook.agents.toolWidth";

/// Chat column width when an app or Nook's browser sits beside it (`EmbeddedSplit.chatWidth`): kept between the chat's
/// minimum and what leaves the side pane its minimum. Before `total` is known (0), only the chat's minimum applies.
export function chatSplitWidth(wanted: number, total: number): number {
  return panelWidth(wanted, EMBEDDED_SPLIT.minimumChat, total, EMBEDDED_SPLIT.minimumApp + EMBEDDED_SPLIT.handle);
}

/// Terminal column width when a terminal sits beside the chat (`PanelSplit.width`): kept between the terminal's minimum
/// and what leaves the chat its readable minimum.
export function terminalSplitWidth(wanted: number, total: number): number {
  return panelWidth(
    wanted,
    EMBEDDED_SPLIT.minimumTerminal,
    total,
    EMBEDDED_SPLIT.minimumChatForTerminal + EMBEDDED_SPLIT.handle,
  );
}

/// Curated web apps that open beside the chat (subset of the Mac's `EmbeddedAppCatalog`).
export const CHAT_SIDE_APPS: readonly ChatSideApp[] = [
  { id: "whatsapp", title: "WhatsApp", url: "https://web.whatsapp.com", symbol: "message-circle", aliases: ["wa", "whats app", "whatsapp web"] },
  { id: "telegram", title: "Telegram", url: "https://web.telegram.org/a/", symbol: "send" },
  { id: "slack", title: "Slack", url: "https://app.slack.com/client", symbol: "messages-square" },
  { id: "discord", title: "Discord", url: "https://discord.com/app", symbol: "message-circle" },
  { id: "teams", title: "Teams", url: "https://teams.microsoft.com", symbol: "users", aliases: ["microsoft teams"] },
  { id: "gmail", title: "Gmail", url: "https://mail.google.com", symbol: "mail", aliases: ["google mail", "mail"] },
  { id: "outlook", title: "Outlook", url: "https://outlook.office.com/mail/", symbol: "mail", aliases: ["hotmail", "outlook mail"] },
  { id: "calendar", title: "Google Calendar", url: "https://calendar.google.com", symbol: "calendar", aliases: ["google agenda", "gcal"] },
  { id: "notion", title: "Notion", url: "https://www.notion.so", symbol: "file-text" },
  { id: "linear", title: "Linear", url: "https://linear.app", symbol: "layers" },
  { id: "github", title: "GitHub", url: "https://github.com", symbol: "code", aliases: ["gh"] },
  { id: "figma", title: "Figma", url: "https://www.figma.com/files/recents-and-sharing", symbol: "layers" },
  { id: "drive", title: "Google Drive", url: "https://drive.google.com", symbol: "folder" },
  { id: "docs", title: "Google Docs", url: "https://docs.google.com/document/", symbol: "file-text" },
  { id: "youtube", title: "YouTube", url: "https://www.youtube.com", symbol: "play", aliases: ["yt"] },
  { id: "spotify", title: "Spotify", url: "https://open.spotify.com", symbol: "music" },
  { id: "x", title: "X", url: "https://x.com", symbol: "messages-square", aliases: ["twitter"] },
  { id: "reddit", title: "Reddit", url: "https://www.reddit.com", symbol: "message-circle" },
];

function key(raw: string): string {
  return raw.toLowerCase().replace(/[^a-z0-9]/g, "");
}

/// Finds a catalog app by id, title or alias, or turns an `https://` address (or bare domain like `notion.so/docs`)
/// into a custom app entry (`EmbeddedAppCatalog.webApp`). Rejects `http://`, spaces, and email addresses.
export function resolveChatSideApp(raw: string): ChatSideApp | null {
  const text = raw.trim();
  if (!text) return null;

  const target = key(text);
  if (target) {
    const exact = CHAT_SIDE_APPS.find(
      (app) => key(app.id) === target || key(app.title) === target || app.aliases?.some((a) => key(a) === target),
    );
    if (exact) return exact;
  }

  if (/\s/.test(text) || text.includes("@") || !text.includes(".")) return null;
  if (/^http:\/\//i.test(text)) return null;
  if (/^[a-z][a-z0-9+.-]*:\/\//i.test(text) && !/^https:\/\//i.test(text)) return null;

  const withScheme = /^https:\/\//i.test(text) ? text : `https://${text}`;
  try {
    const parsed = new URL(withScheme);
    const host = parsed.hostname.toLowerCase();
    if (!host.includes(".") || !/^[a-z0-9.-]+$/.test(host)) return null;
    const name = host.startsWith("www.") ? host.slice(4) : host;
    return { id: `web:${name}`, title: name, url: parsed.toString(), symbol: "globe" };
  } catch {
    return null;
  }
}

/// Filters `CHAT_SIDE_APPS` by query: prefix matches on title/id/alias first, then substring matches.
export function filterChatSideApps(query: string): ChatSideApp[] {
  const q = query.trim().toLowerCase();
  if (!q) return [...CHAT_SIDE_APPS];
  const starts: ChatSideApp[] = [];
  const contains: ChatSideApp[] = [];
  for (const app of CHAT_SIDE_APPS) {
    const names = [app.title, app.id, ...(app.aliases ?? [])].map((n) => n.toLowerCase());
    if (names.some((n) => n.startsWith(q))) starts.push(app);
    else if (names.some((n) => n.includes(q))) contains.push(app);
  }
  return [...starts, ...contains];
}
