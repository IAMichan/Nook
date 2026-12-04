// Items waiting for a session's composer (`ComposerInbox` on the Mac): the side panel's Explain, Ask, Fix, browser
// picks, and PDF spots put text blocks, snippet tiles, and pictures here, and the session's composer takes them in.
import { emit } from "@tauri-apps/api/event";
import { fileRef, type ContextRef } from "./context-refs";
import {
  PDF_POINT_ID_PREFIX,
  pdfPointName,
  pdfPointReference,
  pdfPointSnippet,
  type PickedPdfPoint,
} from "./pdf-point";
import { buildChatAgentDraft, type AgentHandoffLine } from "../chat-agent-handoff";
import { agents } from "../agents.svelte";
import { api } from "../api";
import { toast } from "../toast.svelte";
import { tr } from "../i18n.svelte";

export interface ComposerSnippet {
  ref: ContextRef;
  content: string;
}

export interface ComposerDelivery {
  texts: string[];
  snippets: ComposerSnippet[];
  pictures: string[];
}

/** A chat handed to the new-session composer ("@agent …" in a chat, CH-105). */
export interface PendingChatHandoff {
  id: string;
  task: string;
  ref: ContextRef;
  excerpts: Record<string, string>;
}

const PENDING_CHAT_STORAGE_KEY = "nook.pendingChatAgent";

const empty = (): ComposerDelivery => ({ texts: [], snippets: [], pictures: [] });

function makeId(prefix: string): string {
  const rand = typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
    ? crypto.randomUUID().replace(/-/g, "").slice(0, 8)
    : Math.random().toString(16).slice(2, 10);
  return `${prefix}${rand}`;
}

function readStoredChat(): PendingChatHandoff | null {
  try {
    const raw = localStorage.getItem(PENDING_CHAT_STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as PendingChatHandoff;
    if (parsed && typeof parsed.id === "string" && parsed.ref && parsed.excerpts) return parsed;
  } catch {
    /* ignore malformed or unavailable storage */
  }
  return null;
}

class ComposerInbox {
  waiting = $state<Record<string, ComposerDelivery>>({});
  pendingChat = $state<PendingChatHandoff | null>(null);
  private lastConsumedChatId = "";

  private key(session: string): string {
    return session.replace(/^run:/, "");
  }

  add(text: string, session: string) {
    const key = this.key(session);
    const cur = this.waiting[key] ?? empty();
    this.waiting[key] = { ...cur, texts: [...cur.texts, text] };
  }

  /** A spot clicked in a PDF beside the session, as a snippet tile with a picture of the area around it. */
  addPdfPoint(point: PickedPdfPoint, imagePath: string | null, session: string) {
    const key = this.key(session);
    const id = makeId(PDF_POINT_ID_PREFIX);
    const snippet: ComposerSnippet = {
      ref: pdfPointReference(point, id),
      content: pdfPointSnippet(point),
    };
    const cur = this.waiting[key] ?? empty();
    this.waiting[key] = {
      texts: cur.texts,
      snippets: [...cur.snippets, snippet],
      pictures: imagePath ? [...cur.pictures, imagePath] : cur.pictures,
    };
    toast.success(tr("{name} toegevoegd aan je bericht", "Added {name} to your message", { name: pdfPointName(point) }));
  }

  /** A captured front window (SV-70): its picture plus its untrusted accessibility/OCR text file for the session composer. */
  addWindowCapture(
    session: string,
    options: { imagePath: string; textPath: string | null; name: string; sessionTitle: string },
  ) {
    const key = this.key(session);
    const cur = this.waiting[key] ?? empty();
    const snippets = options.textPath
      ? [...cur.snippets, { ref: fileRef(options.textPath), content: "" }]
      : cur.snippets;
    const pictures = options.imagePath ? [...cur.pictures, options.imagePath] : cur.pictures;
    this.waiting[key] = { texts: cur.texts, snippets, pictures };
    toast.success(
      tr('{name} toegevoegd aan "{session}"', '{name} added to "{session}"', {
        name: options.name,
        session: options.sessionTitle,
      }),
    );
  }

  /** Queues a chat handoff for the new-session composer (`@agent …`), deduplicating cross-window deliveries by id. */
  handChat(handoff: PendingChatHandoff) {
    if (handoff.id === this.lastConsumedChatId || this.pendingChat?.id === handoff.id) return;
    this.pendingChat = handoff;
  }

  /** Takes the pending chat handoff once (from memory or cross-window storage). */
  takePendingChat(): PendingChatHandoff | null {
    const cur = this.pendingChat ?? readStoredChat();
    this.pendingChat = null;
    try {
      localStorage.removeItem(PENDING_CHAT_STORAGE_KEY);
    } catch {
      /* ignore unavailable storage */
    }
    if (!cur || cur.id === this.lastConsumedChatId) return null;
    this.lastConsumedChatId = cur.id;
    return cur;
  }

  /** Whether anything is waiting for a session. */
  has(session: string): boolean {
    const cur = this.waiting[this.key(session)];
    return !!cur && (cur.texts.length > 0 || cur.snippets.length > 0 || cur.pictures.length > 0);
  }

  /** The text blocks for a session, taken out of the inbox (kept for callers expecting strings only). */
  take(session: string): string[] {
    return this.takeDelivery(session).texts;
  }

  /** All pending text blocks, snippet tiles, and pictures for a session, taken out of the inbox. */
  takeDelivery(session: string): ComposerDelivery {
    const key = this.key(session);
    const cur = this.waiting[key];
    if (!cur) return empty();
    delete this.waiting[key];
    return cur;
  }
}

export const composerInbox = new ComposerInbox();

/**
 * Hands a chat conversation to the new-session composer (`AppModel.handChatToAgent`, CH-105): attaches the selected
 * messages as untrusted chat context and opens the Agents composer without sending anything to the chat.
 */
export function handChatToAgent(options: {
  app: string;
  chat: string;
  instruction: string;
  lines: AgentHandoffLine[];
  showMainWindow?: boolean;
}) {
  const draft = buildChatAgentDraft({
    instruction: options.instruction,
    app: options.app,
    chat: options.chat,
    lines: options.lines,
    you: tr("Jij", "You"),
  });
  const handoff: PendingChatHandoff = {
    id: makeId("chat-"),
    task: draft.task,
    ref: draft.ref,
    excerpts: draft.excerpts,
  };
  try {
    localStorage.setItem(PENDING_CHAT_STORAGE_KEY, JSON.stringify(handoff));
  } catch {
    /* same-window memory + event still deliver it */
  }
  composerInbox.handChat(handoff);
  agents.select("new");
  emit("chat-agent-handoff", handoff).catch(() => {});
  if (options.showMainWindow) {
    api.showMain("agents").catch(() => {
      emit("navigate", "agents").catch(() => {});
    });
  } else {
    emit("navigate", "agents").catch(() => {});
  }
}
