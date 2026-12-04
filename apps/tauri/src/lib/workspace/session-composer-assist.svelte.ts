// Shared dictation, inline autocomplete (#1522), and inline model name completion controller for the
// session composers (`RunComposer.svelte` and `NewSession.svelte`, AG-91).
import { autocomplete, composerCompletionDelay, type ComposerSituation } from "../autocomplete";
import { nook } from "../state.svelte";
import { serviceEvents, services, type VoiceEvent } from "../services";
import type { ContextRef } from "./context-refs";
import {
  beginDictation,
  discardDictation,
  finishDictation,
  idleDictation,
  isDictationActive,
  landDictation,
  previewDictation,
  requestDictationSend,
  type ComposerDictationState,
} from "./composer-dictation";
import {
  acceptComposerGhost,
  canShowMirrorGhost,
  carryComposerGhost,
  shouldAskComposerCompletion,
} from "./composer-ghost";
import {
  acceptInlineName,
  inlineNameCandidates,
  matchInlineName,
  modelCandidates,
  type InlineNameMatch,
} from "./inline-models";
import { catalog } from "./models.svelte";
import { workspace } from "./store.svelte";

export interface SessionComposerHost {
  getText: () => string;
  setText: (next: string) => void;
  getTextarea: () => HTMLTextAreaElement | undefined;
  getMentions: () => ContextRef[];
  setMentions: (next: ContextRef[]) => void;
  isPopupOpen: () => boolean;
  isEditing?: () => boolean;
  getSituation: () => Omit<ComposerSituation, "after">;
  onError?: (message: string) => void;
}

export class SessionComposerAssist {
  dictation = $state<ComposerDictationState>(idleDictation());
  voiceLevel = $state(0);
  inlineName = $state<InlineNameMatch | null>(null);
  typingGhost = $state("");
  caret = $state(0);

  private host: SessionComposerHost;
  private prevText = "";
  private prevCaret = 0;
  private dismissedName: { typed: string; start: number } | null = null;
  private ghostTimer: ReturnType<typeof setTimeout> | undefined;
  private ghostSeq = 0;
  private pendingSend: (() => void) | null = null;
  private unlistenDictation: (() => void) | null = null;
  private dictationListenToken = 0;

  constructor(host: SessionComposerHost) {
    this.host = host;
  }

  get dictating(): boolean {
    return isDictationActive(this.dictation);
  }

  /** Ghost suffix shown after the caret in the mirror overlay (inline model name wins over sentence autocomplete). */
  get activeGhost(): string {
    if (this.dictating || this.host.isPopupOpen() || this.host.isEditing?.()) return "";
    const text = this.host.getText();
    if (!text) return "";
    if (this.inlineName) {
      const after = text.slice(this.caret);
      return canShowMirrorGhost(after) ? this.inlineName.remainder : "";
    }
    if (this.typingGhost) {
      const after = text.slice(this.caret);
      return canShowMirrorGhost(after) ? this.typingGhost : "";
    }
    return "";
  }

  /** Mid-line inline model name hint (when non-whitespace follows the caret on the same line). */
  get midLineNameMatch(): InlineNameMatch | null {
    if (this.dictating || this.host.isPopupOpen() || this.host.isEditing?.()) return null;
    if (!this.inlineName) return null;
    const after = this.host.getText().slice(this.caret);
    return canShowMirrorGhost(after) ? null : this.inlineName;
  }

  private get inlineCandidates() {
    return inlineNameCandidates(modelCandidates(workspace.providers, catalog.byAgent));
  }

  private placeCaret(offset: number) {
    this.caret = offset;
    this.prevCaret = offset;
    requestAnimationFrame(() => {
      const el = this.host.getTextarea();
      if (!el) return;
      el.focus();
      el.setSelectionRange(offset, offset);
    });
  }

  /** Syncs tracking after programmatic draft loads or switches. */
  sync(text: string) {
    this.prevText = text;
    this.caret = text.length;
    this.prevCaret = text.length;
    this.clearGhosts();
    if (!text) {
      const el = this.host.getTextarea();
      if (el && typeof document !== "undefined" && document.activeElement === el) {
        this.warm();
      }
    }
  }

  /** Warms the composer's local model and prefills the conversation context (`ComposerCompleter.warm`). */
  warm() {
    if (nook.settings?.autocomplete?.composerSuggestions === false) return;
    if (this.dictating || this.host.isEditing?.()) return;
    const text = this.host.getText();
    const before = text.slice(0, this.caret);
    autocomplete.warmComposer(before, this.host.getSituation()).catch(() => {});
  }

  onFocus() {
    this.warm();
  }

  clearGhosts() {
    clearTimeout(this.ghostTimer);
    this.ghostSeq++;
    this.inlineName = null;
    this.typingGhost = "";
    autocomplete.cancelComposer().catch(() => {});
  }

  /** Cancels pending completion and any active dictation (call on unmount or run switch). */
  dispose() {
    this.clearGhosts();
    if (this.dictating) {
      this.stopListeningSubscription();
      this.dictation = idleDictation();
      this.voiceLevel = 0;
      this.pendingSend = null;
      services.composerDictationCancel().catch(() => {});
    }
  }

  // MARK: Typing & Ghost Completion

  onInput() {
    const text = this.host.getText();
    const el = this.host.getTextarea();
    const at = el?.selectionStart ?? text.length;
    const selEnd = el?.selectionEnd ?? at;
    const prev = this.prevText;
    const prevAt = this.prevCaret;
    this.prevText = text;
    this.caret = at;
    this.prevCaret = at;

    if (this.dictating || this.host.isEditing?.() || selEnd !== at) {
      this.clearGhosts();
      return;
    }

    // 1. Inline model name match (only when typing added characters and popups are closed).
    if (!this.host.isPopupOpen() && text.length > prev.length) {
      const match = matchInlineName(text, at, this.inlineCandidates);
      if (this.dismissedName && (match?.typed !== this.dismissedName.typed || match?.start !== this.dismissedName.start)) {
        this.dismissedName = null;
      }
      if (match && !this.dismissedName) {
        clearTimeout(this.ghostTimer);
        this.ghostSeq++;
        this.typingGhost = "";
        autocomplete.cancelComposer().catch(() => {});
        this.inlineName = match;
        return;
      }
    }
    this.inlineName = null;

    // 2. Carry forward sentence autocomplete when the user types through it.
    if (this.typingGhost) {
      const carried = carryComposerGhost(prev, prevAt, text, at, this.typingGhost);
      if (carried) {
        this.typingGhost = carried;
        return;
      }
    }

    this.typingGhost = "";
    autocomplete.cancelComposer().catch(() => {});
    this.scheduleCompletion(false);
  }

  onSelectionChange() {
    const text = this.host.getText();
    const el = this.host.getTextarea();
    if (!el) return;
    const start = el.selectionStart ?? text.length;
    const end = el.selectionEnd ?? start;
    if (start !== this.caret || end !== start) {
      this.caret = start;
      this.prevCaret = start;
      if (end !== start || text === this.prevText) {
        this.clearGhosts();
      }
    }
  }

  onBlur() {
    this.clearGhosts();
  }

  private scheduleCompletion(continuing: boolean) {
    clearTimeout(this.ghostTimer);
    if (nook.settings?.autocomplete?.composerSuggestions === false) {
      this.typingGhost = "";
      return;
    }
    const snapshot = this.host.getText();
    const at = this.caret;
    const before = snapshot.slice(0, at);
    const after = snapshot.slice(at);
    const eligible = shouldAskComposerCompletion({
      before,
      after,
      isDictating: this.dictating,
      isEditing: !!this.host.isEditing?.(),
      isPopupOpen: this.host.isPopupOpen(),
      hasInlineName: !!this.inlineName,
    });
    if (!eligible) {
      this.typingGhost = "";
      return;
    }
    const delay = composerCompletionDelay(nook.settings?.autocomplete, !!nook.info?.brainLocal, continuing);
    const seq = ++this.ghostSeq;
    const situation: ComposerSituation = { ...this.host.getSituation(), after };
    this.ghostTimer = setTimeout(async () => {
      try {
        const result = await autocomplete.composer(before, continuing, situation);
        if (
          seq === this.ghostSeq &&
          this.host.getText() === snapshot &&
          this.caret === at &&
          !this.dictating &&
          !this.host.isPopupOpen() &&
          !this.inlineName
        ) {
          this.typingGhost = result?.shown ?? "";
        }
      } catch {
        if (seq === this.ghostSeq) this.typingGhost = "";
      }
    }, delay);
  }

  /** Accepts the active inline model name (Tab) and turns it into an `@<label>` mention + model ContextRef. */
  acceptModelName(): boolean {
    const match = this.inlineName;
    if (!match) return false;
    const text = this.host.getText();
    const accepted = acceptInlineName(match, text);
    this.inlineName = null;
    this.dismissedName = null;
    if (!accepted) return false;
    this.host.setText(accepted.text);
    this.prevText = accepted.text;
    const mentions = this.host.getMentions();
    if (!mentions.some((m) => m.kind === accepted.ref.kind && m.id === accepted.ref.id)) {
      this.host.setMentions([...mentions, accepted.ref]);
    }
    this.placeCaret(accepted.caret);
    return true;
  }

  /** Accepts next word (Tab) or full sentence completion (Shift+Tab). */
  acceptGhost(all: boolean): boolean {
    if (!this.typingGhost) return false;
    const text = this.host.getText();
    const ac = nook.settings?.autocomplete;
    const accepted = acceptComposerGhost(
      text,
      this.caret,
      this.typingGhost,
      all,
      ac?.punctuationWithWord ?? true,
      ac?.trailingSpace ?? true,
    );
    this.host.setText(accepted.text);
    this.prevText = accepted.text;
    this.typingGhost = accepted.remaining;
    this.placeCaret(accepted.caret);
    if (accepted.consumedAll && !all) {
      this.scheduleCompletion(true);
    }
    return true;
  }

  /**
   * Handles dictation Escape, inline model name Tab/Esc, and inline completion Tab/Shift+Tab/Esc.
   * Returns true if the event was handled.
   */
  handleKeydown(e: KeyboardEvent): boolean {
    if (this.dictating) {
      if (e.key === "Escape") {
        e.preventDefault();
        this.discardDictation();
        return true;
      }
      return false;
    }
    if (this.host.isPopupOpen()) return false;
    if (this.inlineName) {
      if (e.key === "Tab" && !e.shiftKey) {
        if (this.acceptModelName()) {
          e.preventDefault();
          return true;
        }
      }
      if (e.key === "Escape") {
        e.preventDefault();
        this.dismissedName = { typed: this.inlineName.typed, start: this.inlineName.start };
        this.inlineName = null;
        return true;
      }
    }
    if (this.typingGhost) {
      if (e.key === "Tab") {
        e.preventDefault();
        this.acceptGhost(e.shiftKey);
        return true;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        this.clearGhosts();
        return true;
      }
    }
    return false;
  }

  // MARK: Dictation

  async toggleDictation() {
    if (this.dictating) {
      this.finishDictation();
      return;
    }
    await this.startDictation();
  }

  async startDictation() {
    if (this.dictating) return;
    this.clearGhosts();
    const el = this.host.getTextarea();
    const body = this.host.getText();
    const hasFocus = typeof document !== "undefined" && document.activeElement === el;
    const selStart = hasFocus ? el?.selectionStart ?? body.length : body.length;
    const selEnd = hasFocus ? el?.selectionEnd ?? selStart : selStart;
    const begun = beginDictation(this.dictation, body, selStart, selEnd);
    if (!begun.started) return;
    this.dictation = begun.state;
    this.voiceLevel = 0;
    this.pendingSend = null;
    el?.focus();

    const token = ++this.dictationListenToken;
    this.stopListeningSubscription();
    const unlisten = await serviceEvents.onComposerDictation((ev) => {
      if (token !== this.dictationListenToken) return;
      this.handleVoiceEvent(ev);
    });
    if (token !== this.dictationListenToken) {
      unlisten();
      return;
    }
    this.unlistenDictation = unlisten;

    try {
      await services.composerDictationStart();
    } catch (err) {
      this.stopListeningSubscription();
      const discarded = discardDictation(this.dictation);
      this.dictation = discarded.state;
      this.voiceLevel = 0;
      this.pendingSend = null;
      this.host.onError?.(String(err));
    }
  }

  finishDictation() {
    const fin = finishDictation(this.dictation);
    this.dictation = fin.state;
    if (fin.shouldStopMic) {
      services.composerDictationFinish().catch(() => {});
    }
  }

  /**
   * Send pressed while dictating: finishes recording and runs `deliver` once the words land.
   * Returns false when not dictating so the caller sends immediately as usual.
   */
  sendWhenReady(deliver: () => void): boolean {
    if (!this.dictating) return false;
    this.pendingSend = deliver;
    const req = requestDictationSend(this.dictation);
    this.dictation = req.state;
    if (req.shouldStopMic) {
      services.composerDictationFinish().catch(() => {});
    }
    return true;
  }

  discardDictation() {
    const wasListening = this.dictation.phase === "listening";
    const discarded = discardDictation(this.dictation);
    if (discarded.before === null) return;
    this.dictation = discarded.state;
    this.voiceLevel = 0;
    this.pendingSend = null;
    this.stopListeningSubscription();
    if (wasListening) {
      services.composerDictationCancel().catch(() => {});
    }
    this.host.setText(discarded.before);
    this.prevText = discarded.before;
    this.placeCaret(discarded.before.length);
  }

  private handleVoiceEvent(ev: VoiceEvent) {
    if (!this.dictating) return;
    this.voiceLevel = ev.level ?? 0;

    if (ev.phase === "listening") {
      if (ev.text) {
        const preview = previewDictation(this.dictation, ev.text);
        this.host.setText(preview.text);
        this.prevText = preview.text;
        this.caret = preview.caret;
        this.prevCaret = preview.caret;
      }
      return;
    }

    if (ev.phase === "working") {
      if (this.dictation.phase === "listening") {
        this.dictation = { ...this.dictation, phase: "finishing" };
      }
      return;
    }

    if (ev.phase === "error") {
      this.stopListeningSubscription();
      const discarded = discardDictation(this.dictation);
      this.dictation = discarded.state;
      this.voiceLevel = 0;
      this.pendingSend = null;
      if (discarded.before !== null) {
        this.host.setText(discarded.before);
        this.prevText = discarded.before;
      }
      if (ev.error) this.host.onError?.(ev.error);
      return;
    }

    if (ev.phase === "idle") {
      this.stopListeningSubscription();
      this.voiceLevel = 0;
      if (ev.result !== null) {
        const landed = landDictation(this.dictation, ev.result);
        this.dictation = landed.state;
        const send = this.pendingSend;
        this.pendingSend = null;
        this.host.setText(landed.text);
        this.prevText = landed.text;
        this.placeCaret(landed.caret);
        if (landed.send && send && landed.text.trim()) {
          queueMicrotask(() => send());
        }
      } else {
        // Cancelled externally (e.g. another voice surface took the microphone): release lock, keep text.
        this.dictation = idleDictation();
        this.pendingSend = null;
      }
    }
  }

  private stopListeningSubscription() {
    this.dictationListenToken++;
    this.unlistenDictation?.();
    this.unlistenDictation = null;
  }
}
