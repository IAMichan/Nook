// Model mentions (`ModelMention` in ComposerCore.swift) and inline model name completion
// (`ComposerInlineName.swift` on the Mac, AG-91):
// - `@opus` lists matching models from connected agents in the `@` popup.
// - Typing a model name straight into the composer without `@` (from the 3rd letter, e.g. "opu" -> "s 4.7",
//   "gpt-6 s" -> "ol", "opus 4.7" -> " (Claude Opus 4.7)") shows the rest of the name as grey text after
//   the caret, and Tab turns what was typed into the same `@<label>` mention + model ContextRef.

import type { CatalogModel } from "./models.svelte";
import type { ProviderInfo } from "./api";
import { mentionToken, type ContextRef } from "./context-refs";

export interface ModelCandidate {
  agent: string;
  agentName: string;
  model: string;
  name: string;
}

export interface InlineNameCandidate {
  /** The model name as people write it ("Claude Opus 4.7"). */
  label: string;
  /** The ContextRef Tab inserts in its place. */
  ref: ContextRef;
}

export interface InlineNameMatch {
  candidate: InlineNameCandidate;
  /** UTF-16 offset where the typed words start in the text. */
  start: number;
  /** The typed text that will be replaced when accepted. */
  typed: string;
  /** Grey text shown after the caret: rest of the name, or ` (<label>)` when matched to the end from mid-name. */
  remainder: string;
}

/** Under three letters, ordinary words like "he" or "ma" would keep suggesting names. */
export const MINIMUM_LETTERS = 3;
/** Enough for the longest name anyone types out: "Claude Opus 5.5", "GPT-5.3 Codex Spark". */
export const MAXIMUM_WORDS = 4;

/** The reference's id: `<agent>/<model>`, so the agent knows where to send a delegated task. */
export function modelMentionId(agent: string, model: string): string {
  return `${agent}/${model}`;
}

/** The ContextRef for a model candidate; its label reads `"Opus 4.6 · Claude Code"`. */
export function modelMentionRef(candidate: ModelCandidate): ContextRef {
  return {
    kind: "model",
    id: modelMentionId(candidate.agent, candidate.model),
    label: `${candidate.name} \u00b7 ${candidate.agentName}`,
  };
}

/**
 * Every connected (supported + installed, non-ACP) agent's models as candidates, in the agents' order.
 * ACP agents you added yourself are left out: `delegate_task` cannot start them.
 */
export function modelCandidates(
  providers: Pick<ProviderInfo, "provider" | "name" | "supported" | "executable">[],
  byAgent: Record<string, CatalogModel[]>,
): ModelCandidate[] {
  const out: ModelCandidate[] = [];
  for (const p of providers) {
    if (!p.supported || !p.executable || p.provider === "acp") continue;
    const models = byAgent[p.provider] ?? [];
    for (const m of models) {
      out.push({ agent: p.provider, agentName: p.name, model: m.id, name: m.name });
    }
  }
  return out;
}

function queryWords(query: string): string[] {
  return query
    .toLowerCase()
    .split(/[:/\-\s]+/u)
    .filter(Boolean);
}

/**
 * Candidates matching an `@` query, in order; returns none for an empty query so a bare `@` lists
 * files and sessions.
 */
export function matchModelMentions(query: string, candidates: ModelCandidate[], limit = 4): ModelCandidate[] {
  const words = queryWords(query);
  if (!words.length) return [];
  const seen = new Set<string>();
  const out: ModelCandidate[] = [];
  for (const c of candidates) {
    const key = modelMentionId(c.agent, c.model);
    if (seen.has(key)) continue;
    const haystack = `${c.name} ${c.model} ${c.agentName} ${c.agent}`.toLowerCase();
    if (words.every((w) => haystack.includes(w))) {
      seen.add(key);
      out.push(c);
      if (out.length >= limit) break;
    }
  }
  return out;
}

/** Models the composer can name inline, once each by lowercased name (first agent wins). */
export function inlineNameCandidates(models: ModelCandidate[]): InlineNameCandidate[] {
  const seen = new Set<string>();
  const out: InlineNameCandidate[] = [];
  for (const model of models) {
    const key = model.name.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ label: model.name, ref: modelMentionRef(model) });
  }
  return out;
}

/** A word in the message starts after whitespace or an opening bracket/quote; `@`, `#`, `$`, `/` stay attached. */
function isBoundary(ch: string): boolean {
  return /\s/u.test(ch) || `([{"'\``.includes(ch);
}

function isLabelBoundary(ch: string): boolean {
  return /\s/u.test(ch) || "-_/".includes(ch);
}

function isLetter(ch: string): boolean {
  return /\p{L}/u.test(ch);
}

function runStarts(line: string[]): number[] {
  const starts: number[] = [];
  for (let i = line.length - 1; i >= 0 && starts.length < MAXIMUM_WORDS; i--) {
    if (!isBoundary(line[i]) && (i === 0 || isBoundary(line[i - 1]))) {
      starts.push(i);
    }
  }
  return starts.reverse();
}

function wordMatch(labelLower: string, typedLower: string): number | null {
  const chars = Array.from(labelLower);
  const wanted = Array.from(typedLower);
  if (wanted.length > chars.length) return null;
  for (let i = 0; i <= chars.length - wanted.length; i++) {
    if (i > 0 && !isLabelBoundary(chars[i - 1])) continue;
    let ok = true;
    for (let j = 0; j < wanted.length; j++) {
      if (chars[i + j] !== wanted[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return null;
}

/**
 * Finds the inline model name being typed right before `caret` (UTF-16 offset in `text`).
 * Longest run of words that starts a word of a candidate name wins, then earliest candidate.
 * Returns null while the caret sits inside a word, after a space, or on a `/command` line.
 */
export function matchInlineName(
  text: string,
  caret: number,
  candidates: InlineNameCandidate[],
): InlineNameMatch | null {
  if (!candidates.length || caret < 0 || caret > text.length) return null;
  if (caret < text.length && !/^\s/u.test(text.slice(caret))) return null;
  const before = text.slice(0, caret);
  const nl = Math.max(before.lastIndexOf("\n"), before.lastIndexOf("\r"));
  const lineStart = nl >= 0 ? nl + 1 : 0;
  const lineStr = before.slice(lineStart);
  const line = Array.from(lineStr);
  if (!line.length) return null;
  if (/\s/u.test(line[line.length - 1]) || line[0] === "/") return null;

  for (const startIdx of runStarts(line)) {
    const typedChars = line.slice(startIdx);
    if (typedChars.length < MINIMUM_LETTERS || !isLetter(typedChars[0])) continue;
    const typed = typedChars.join("");
    const folded = typed.toLowerCase();
    for (const candidate of candidates) {
      const labelChars = Array.from(candidate.label);
      const matchIdx = wordMatch(candidate.label.toLowerCase(), folded);
      if (matchIdx === null) continue;
      const rest = labelChars.slice(matchIdx + typedChars.length).join("");
      const remainder = rest.length === 0 && matchIdx > 0 ? ` (${candidate.label})` : rest;
      // The whole name typed out from its first letter: nothing left to show, and don't fall back to shorter run.
      if (!remainder) return null;
      const offset = lineStart + line.slice(0, startIdx).join("").length;
      return { candidate, start: offset, typed, remainder };
    }
  }
  return null;
}

/**
 * Replaces the typed words of `match` in `text` with `@<label> ` (matching `ComposerContext.pick`) and returns
 * the new text, caret offset, and model `ContextRef`. Returns null if `text` no longer holds `match.typed` at `match.start`.
 */
export function acceptInlineName(
  match: InlineNameMatch,
  text: string,
): { text: string; caret: number; ref: ContextRef } | null {
  const end = match.start + match.typed.length;
  if (text.slice(match.start, end) !== match.typed) return null;
  const token = mentionToken(match.candidate.ref);
  const tail = text.slice(end);
  const needsSpace = tail.length === 0 || !/^\s/u.test(tail);
  const inserted = needsSpace ? `${token} ` : token;
  const nextText = text.slice(0, match.start) + inserted + tail;
  const caret = match.start + token.length + 1;
  return { text: nextText, caret: Math.min(caret, nextText.length), ref: match.candidate.ref };
}
