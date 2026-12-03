// Dictating into a session composer (`ComposerDictation` and `ComposerDictationBar` on the Mac, AG-91):
// the microphone listens, spoken words land where the caret was when it started (replacing any selection),
// and the field stays read-only until they land. Send while listening finishes and sends once the words
// are in; Escape or Discard restores the pre-dictation draft and drops any waiting send.

export type DictationPhase = "idle" | "listening" | "finishing";

export interface ComposerDictationState {
  phase: DictationPhase;
  /** Draft text when the recording started. */
  base: string;
  /** UTF-16 selection start in `base`. */
  start: number;
  /** UTF-16 selection end in `base`. */
  end: number;
  /** Send was pressed while dictating: deliver once the words land. */
  sendsWhenDone: boolean;
}

export function idleDictation(): ComposerDictationState {
  return { phase: "idle", base: "", start: 0, end: 0, sendsWhenDone: false };
}

export function isDictationActive(state: ComposerDictationState): boolean {
  return state.phase !== "idle";
}

/** Spoken words after `base`, with one space between them when `base` does not end in whitespace. */
export function joinSpoken(base: string, spoken: string): string {
  const clean = spoken.trim();
  if (!clean) return base;
  if (!base) return clean;
  return /\s$/u.test(base) ? base + clean : `${base} ${clean}`;
}

/**
 * Inserts `spoken` in place of `[start, end)` of `base`, adding a space on either side where words would
 * otherwise touch (never adding a space before whitespace or punctuation). Returns the combined text and
 * the caret immediately after the spoken words.
 */
export function insertSpoken(
  spoken: string,
  base: string,
  start: number,
  end: number,
): { text: string; caret: number } {
  const validRange = start >= 0 && end >= start && end <= base.length;
  if (!validRange) {
    const text = joinSpoken(base, spoken);
    return { text, caret: text.length };
  }
  const clean = spoken.trim();
  if (!clean) return { text: base, caret: start };
  const head = joinSpoken(base.slice(0, start), clean);
  const tail = base.slice(end);
  const firstTail = tail.length ? Array.from(tail)[0] : "";
  const gap = !firstTail || /[\s\p{P}]/u.test(firstTail) ? "" : " ";
  return { text: head + gap + tail, caret: head.length };
}

/** Starts a recording on top of `body`, inserting at `[start, end)` (defaults to the end of `body`). */
export function beginDictation(
  state: ComposerDictationState,
  body: string,
  start?: number,
  end?: number,
): { state: ComposerDictationState; started: boolean } {
  if (state.phase !== "idle") return { state, started: false };
  const valid =
    typeof start === "number" &&
    typeof end === "number" &&
    start >= 0 &&
    end >= start &&
    end <= body.length;
  return {
    started: true,
    state: {
      phase: "listening",
      base: body,
      start: valid ? start : body.length,
      end: valid ? end : body.length,
      sendsWhenDone: false,
    },
  };
}

/** What the composer shows with `spoken` heard so far, plus the caret position right after it. */
export function previewDictation(
  state: ComposerDictationState,
  spoken: string,
): { text: string; caret: number } {
  return insertSpoken(spoken, state.base, state.start, state.end);
}

/** Stop listening and keep the words; `shouldStopMic` is true when it was actively listening. */
export function finishDictation(state: ComposerDictationState): {
  state: ComposerDictationState;
  shouldStopMic: boolean;
} {
  if (state.phase !== "listening") return { state, shouldStopMic: false };
  return { state: { ...state, phase: "finishing" }, shouldStopMic: true };
}

/** Send pressed while dictating: finish and send once the words land. */
export function requestDictationSend(state: ComposerDictationState): {
  state: ComposerDictationState;
  shouldStopMic: boolean;
} {
  if (!isDictationActive(state)) return { state, shouldStopMic: false };
  const next: ComposerDictationState = { ...state, sendsWhenDone: true };
  if (next.phase === "listening") {
    return { state: { ...next, phase: "finishing" }, shouldStopMic: true };
  }
  return { state: next, shouldStopMic: false };
}

/** Recording delivered its final words: returns the new draft, caret, whether to send now, and idle state. */
export function landDictation(
  state: ComposerDictationState,
  spoken: string,
): { state: ComposerDictationState; text: string; caret: number; send: boolean } {
  const { text, caret } = insertSpoken(spoken, state.base, state.start, state.end);
  const send = state.sendsWhenDone && isDictationActive(state);
  return { state: idleDictation(), text, caret, send };
}

/** Discards the recording: returns the pre-dictation draft (or null if idle) and resets to idle. */
export function discardDictation(state: ComposerDictationState): {
  state: ComposerDictationState;
  before: string | null;
} {
  if (!isDictationActive(state)) return { state, before: null };
  return { state: idleDictation(), before: state.base };
}

/** Normalized heights (0.2..1) for the 12 voice-level bars in `ComposerDictationBar`. */
export function barLevels(level: number, count = 12): number[] {
  const clamped = Math.max(0, Math.min(1, Number.isFinite(level) ? level : 0));
  return Array.from({ length: count }, (_, index) => {
    const shape = 0.4 + 0.6 * Math.abs(Math.sin(index * 1.7));
    return 0.2 + 0.8 * clamped * shape;
  });
}
