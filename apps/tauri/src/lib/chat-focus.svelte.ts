// A message to show in the conversation, chat, or agent session on screen: Search Everything opens a hit right where
// it matched (`AppModel.openSearchHit`, `ChatTranscript.reveal`, CH-09). The transcript scrolls to it and lights it
// for a moment.
const HIGHLIGHT_MS = 2200;

class ChatFocus {
  /** Nook conversation: message to bring into view, until `Chat.svelte` has shown it. */
  messageId = $state<string | null>(null);
  /** Nook conversation: message marked as found, for a moment after it was shown. */
  marked = $state<string | null>(null);

  /** Chat tab: inbox chat key + message id to reveal (`ChatTranscript.reveal`). */
  chatTarget = $state<{ key: string; messageId: string } | null>(null);
  /** Chat tab: message currently lit after scrolling to it. */
  markedChat = $state<{ key: string; messageId: string } | null>(null);

  /** Agent session (run, live, or past): session selection id + event/message anchor to reveal. */
  sessionTarget = $state<{ sessionId: string; anchor: string } | null>(null);
  /** Agent session: event/message currently lit after scrolling to it. */
  markedSession = $state<{ sessionId: string; anchor: string } | null>(null);

  private chatTimer: ReturnType<typeof setTimeout> | null = null;
  private sessionTimer: ReturnType<typeof setTimeout> | null = null;

  show(messageId: string) {
    this.messageId = messageId;
  }

  showChat(key: string, messageId: string) {
    if (!key || !messageId) return;
    this.chatTarget = { key, messageId };
  }

  markChat(key: string, messageId: string) {
    if (this.chatTimer) clearTimeout(this.chatTimer);
    this.markedChat = { key, messageId };
    this.chatTimer = setTimeout(() => {
      if (this.markedChat?.key === key && this.markedChat?.messageId === messageId) {
        this.markedChat = null;
      }
      this.chatTimer = null;
    }, HIGHLIGHT_MS);
  }

  clearChat(key?: string) {
    if (!key || this.chatTarget?.key === key) this.chatTarget = null;
  }

  showSession(sessionId: string, anchor: string) {
    if (!sessionId || !anchor) return;
    this.sessionTarget = { sessionId, anchor };
  }

  markSession(sessionId: string, anchor: string) {
    if (this.sessionTimer) clearTimeout(this.sessionTimer);
    this.markedSession = { sessionId, anchor };
    this.sessionTimer = setTimeout(() => {
      if (this.markedSession?.sessionId === sessionId && this.markedSession?.anchor === anchor) {
        this.markedSession = null;
      }
      this.sessionTimer = null;
    }, HIGHLIGHT_MS);
  }

  clearSession(sessionId?: string) {
    if (!sessionId || this.sessionTarget?.sessionId === sessionId) this.sessionTarget = null;
  }
}

export const chatFocus = new ChatFocus();
