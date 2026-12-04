// Pure routing & paging helpers for revealing matched messages from Search Everything (`AppModel.openSearchHit`,
// `ChatTranscript.reveal`, CH-09).

export interface ChatSearchTarget {
  app: string;
  chatId: string;
  key: string;
}

/**
 * Parses a search document id for a chat hit (`"chat:<app>:<chatId>"`) into its app, raw chat id,
 * and shared-inbox key (`"<app>#<chatId>"`). Preserves colons inside `<chatId>` (e.g. Matrix room ids
 * or multi-account WhatsApp prefixes).
 */
export function parseChatSearchHit(docId: string): ChatSearchTarget | null {
  if (!docId.startsWith("chat:")) return null;
  const rest = docId.slice("chat:".length);
  const sep = rest.indexOf(":");
  if (sep <= 0) return null;
  const app = rest.slice(0, sep);
  const chatId = rest.slice(sep + 1);
  if (!app || !chatId) return null;
  return { app, chatId, key: `${app}#${chatId}` };
}

/**
 * Resolves a session search document id (`"run:<id>"`, `"past:<kind>:<id>"`, or `"session:<id>"` / raw id)
 * into the selection key used by `agents.select(...)` and `chatFocus.showSession(...)`.
 */
export function resolveSessionSelectionId(docId: string): string {
  if (docId.startsWith("run:") || docId.startsWith("past:")) return docId;
  const sep = docId.indexOf(":");
  return sep >= 0 ? docId.slice(sep + 1) : docId;
}

export interface PagingRevealInput {
  hasTarget: boolean;
  foundInList: boolean;
  hasOlder: boolean;
  loadingOlder: boolean;
  pagesLoaded: number;
  maxPages?: number;
}

/**
 * Decides whether `ChatDetail` should fetch one more page of older messages while trying to reveal
 * a search hit that is older than the currently loaded window.
 */
export function shouldPageOlderForReveal(input: PagingRevealInput): boolean {
  const maxPages = input.maxPages ?? 6;
  return (
    input.hasTarget &&
    !input.foundInList &&
    input.hasOlder &&
    !input.loadingOlder &&
    input.pagesLoaded < maxPages
  );
}
