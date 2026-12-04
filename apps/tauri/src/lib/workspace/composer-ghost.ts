// Session composer inline autocomplete helpers (`ComposerCompletion` and `ComposerInlineGhost` on the Mac, #1522 / AG-91).
import { nextChunk } from "../autocomplete";

export interface ComposerCompletionCheck {
  before: string;
  after: string;
  isDictating: boolean;
  isEditing: boolean;
  isPopupOpen: boolean;
  hasInlineName: boolean;
}

/**
 * Whether the composer should request an inline sentence completion (`ComposerCompletion.asks` on the Mac):
 * something typed, caret at the end of its line, not dictating/editing, no `/`, `@`, `#`, `$` popup active,
 * and no inline model name already showing.
 */
export function shouldAskComposerCompletion(input: ComposerCompletionCheck): boolean {
  if (input.isDictating || input.isEditing || input.isPopupOpen || input.hasInlineName) return false;
  const { before, after } = input;
  if (!/\S/u.test(before)) return false;
  if (/[\r\n]$/u.test(before)) return false;
  // Caret must sit at the end of its line (nothing non-whitespace after it before the next newline).
  if (!/^[^\S\r\n]*(?:\r?\n|$)/.test(after)) return false;
  const nl = Math.max(before.lastIndexOf("\n"), before.lastIndexOf("\r"));
  const line = nl >= 0 ? before.slice(nl + 1) : before;
  if (line.startsWith("/")) return false;
  if (!/\s$/u.test(line)) {
    const words = line.split(/\s+/u);
    const lastWord = words[words.length - 1] ?? "";
    if (lastWord.length > 0 && "@#$".includes(lastWord[0])) return false;
  }
  return true;
}

/**
 * True when an inline ghost suffix can be overlaid right after the caret in the mirror layer without colliding
 * with non-whitespace text later on the same line.
 */
export function canShowMirrorGhost(after: string): boolean {
  return /^[^\S\r\n]*(?:\r?\n|$)/.test(after);
}

/**
 * Carries an active ghost suffix across typing (`ComposerInlineGhost.carried` / `ComposerCompletion.carried`):
 * when the user inserts characters at `prevCaret` that match the start of `ghost`, consumes that prefix smoothly
 * and keeps the rest grey; any other edit clears the ghost.
 */
export function carryComposerGhost(
  prevText: string,
  prevCaret: number,
  nextText: string,
  nextCaret: number,
  ghost: string,
): string {
  if (!ghost) return "";
  if (nextText.length <= prevText.length || prevCaret < 0 || prevCaret > prevText.length) return "";
  const added = nextText.length - prevText.length;
  if (nextCaret !== prevCaret + added) return "";
  if (nextText.slice(0, prevCaret) !== prevText.slice(0, prevCaret)) return "";
  if (nextText.slice(prevCaret + added) !== prevText.slice(prevCaret)) return "";
  const inserted = nextText.slice(prevCaret, prevCaret + added);
  if (!inserted || !ghost.startsWith(inserted)) return "";
  const rest = ghost.slice(inserted.length);
  return /\S/u.test(rest) ? rest : "";
}

/**
 * Accepts the next word (`Tab`, `all = false`) or the entire inline completion (`Shift+Tab`, `all = true`)
 * at `caret` (`ComposerInlineGhost.acceptingText`).
 */
export function acceptComposerGhost(
  text: string,
  caret: number,
  ghost: string,
  all: boolean,
  punctuationWithWord = true,
  trailingSpace = true,
): { text: string; caret: number; remaining: string; consumedAll: boolean } {
  if (!ghost || caret < 0 || caret > text.length) {
    return { text, caret, remaining: "", consumedAll: true };
  }
  const taken = all ? ghost : nextChunk(ghost, punctuationWithWord, trailingSpace) || ghost;
  const nextText = text.slice(0, caret) + taken + text.slice(caret);
  const nextCaret = caret + taken.length;
  const rest = ghost.slice(taken.length);
  const consumedAll = !/\S/u.test(rest);
  return {
    text: nextText,
    caret: nextCaret,
    remaining: consumedAll ? "" : rest,
    consumedAll,
  };
}
