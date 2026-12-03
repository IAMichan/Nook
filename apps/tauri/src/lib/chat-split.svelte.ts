// Reactive state for the split pane beside the Nook chat: mutually exclusive between an embedded app, Nook's browser
// and a terminal, with persisted widths for the chat column (app/browser) and the terminal column.
import {
  CHAT_WIDTH_KEY,
  EMBEDDED_SPLIT,
  TERMINAL_WIDTH_KEY,
  type ChatSideApp,
  type ChatSideKind,
} from "./chat-split";
import { storeWidth, storedWidth } from "./panel-resize";
import type { ChatTerminal } from "./types";

class ChatSplitState {
  app = $state<ChatSideApp | null>(null);
  browser = $state(false);
  terminal = $state<{ folder: string | null; id: string | null } | null>(null);
  chatWidth = $state(storedWidth(CHAT_WIDTH_KEY, EMBEDDED_SPLIT.defaultChatWidth));
  terminalWidth = $state(storedWidth(TERMINAL_WIDTH_KEY, EMBEDDED_SPLIT.defaultTerminalWidth));

  get kind(): ChatSideKind | null {
    if (this.app) return "app";
    if (this.browser) return "browser";
    if (this.terminal) return "terminal";
    return null;
  }

  get open(): boolean {
    return this.kind !== null;
  }

  openApp(app: ChatSideApp) {
    this.browser = false;
    this.terminal = null;
    this.app = app;
  }

  openBrowser() {
    this.app = null;
    this.terminal = null;
    this.browser = true;
  }

  openTerminal(terminal?: Partial<ChatTerminal> | null) {
    this.app = null;
    this.browser = false;
    this.terminal = { folder: terminal?.folder ?? null, id: terminal?.id ?? null };
  }

  close() {
    this.app = null;
    this.browser = false;
    this.terminal = null;
  }

  setChatWidth(width: number) {
    this.chatWidth = width;
    storeWidth(CHAT_WIDTH_KEY, width);
  }

  resetChatWidth() {
    this.setChatWidth(EMBEDDED_SPLIT.defaultChatWidth);
  }

  setTerminalWidth(width: number) {
    this.terminalWidth = width;
    storeWidth(TERMINAL_WIDTH_KEY, width);
  }

  resetTerminalWidth() {
    this.setTerminalWidth(EMBEDDED_SPLIT.defaultTerminalWidth);
  }
}

export const chatSplit = new ChatSplitState();
