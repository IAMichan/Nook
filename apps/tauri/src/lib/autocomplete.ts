// Autocomplete Anywhere: the calls behind Settings › Autocomplete and the ghost-text window. Same shapes as the Rust
// structs (serde, camelCase).
import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";

export type TriState = "inherit" | "on" | "off";
export type EscapeAction = "dismiss" | "pauseBriefly" | "offUntilAppSwitch";
export type EngineChoice = "local" | "brain";
export type LocalServer = "auto" | "ollama" | "lmstudio";

export interface AppRule {
  enabled: TriState;
  midLine: TriState;
  leaveTab: boolean;
  learn: boolean;
  instructions: string;
}

export interface SiteRule {
  enabled: TriState;
  instructions: string;
}

export interface AutocompleteSettings {
  enabled: boolean;
  enabledByDefault: boolean;
  maxWords: number;
  midLine: boolean;
  eagerness: number;
  trailingSpace: boolean;
  punctuationWithWord: boolean;
  escape: EscapeAction;
  delayMilliseconds: number;
  engine: EngineChoice;
  localServer: LocalServer;
  model: string;
  windowContext: boolean;
  memoryContext: boolean;
  clipboardContext: boolean;
  learn: boolean;
  learnWithoutSuggestion: boolean;
  personalStrength: number;
  personalHintsDismissed: boolean;
  instructions: string;
  apps: Record<string, AppRule>;
  sites: Record<string, SiteRule>;
  emoji: boolean;
  skinTone: number;
  emojiGender: number;
  emoticons: boolean;
  matchSpelling: boolean;
  acceptWord: string;
  acceptAll: string;
  menuBarCount?: boolean;
  composerSuggestions?: boolean;
  composerModel?: string;
}

export interface WritingSample {
  app: string;
  text: string;
  date: string;
  context?: string;
}

export interface AutocompleteStatus {
  state: "unsupported" | "off" | "checking" | "ready" | "paused" | "noModel" | "";
  detail: string;
  engine: string;
  local: boolean;
}

export interface Day {
  shown: number;
  accepted: number;
  takes: number;
  words: number;
  characters: number;
}

export interface StatsSummary {
  today: Day;
  week: Day;
  total: Day;
  acceptance: number;
  minutesSaved: number;
  streak: number;
  topApps: [string, { takes: number; words: number }][];
}

export interface SeenApp {
  id: string;
  name: string;
}

export interface AutocompleteView {
  status: AutocompleteStatus;
  stats: StatsSummary;
  seenApps: SeenApp[];
  lastSite?: string | null;
  offByDefault: string[];
  acceptKeys: string[];
  paused: boolean;
  sampleCount: number;
  samples: WritingSample[];
}

export interface PlaygroundResult {
  raw: string;
  shown: string | null;
  milliseconds: number;
  prompt: string;
  engine: string;
  confidence: boolean;
}

export interface EmojiChoice {
  emoji: string;
  name: string;
}

export interface EmojiChoices {
  query: string;
  choices: EmojiChoice[];
}

export interface PickerLayout {
  cell: number;
  padding: number;
  footer: number;
  columns: number;
  rows: number;
}

export type GhostEvent =
  | { kind: "text"; text: string; caretHeight: number }
  | { kind: "picker"; choices: EmojiChoice[]; selected: number; query: string; layout: PickerLayout };

export interface ComposerSituation {
  recipient?: string | null;
  project?: string | null;
  lastAnswer?: string | null;
  hint?: string | null;
  after?: string | null;
}

export type ComposerModelChoice =
  | { kind: "same" }
  | { kind: "local"; model: string }
  | { kind: "brain" }
  | { kind: "api"; provider: string; model: string };

/** Parses `AutocompleteSettings.composerModel` (`ComposerCompletion.Choice` on the Mac). */
export function parseComposerModelChoice(stored: string | null | undefined): ComposerModelChoice {
  const raw = stored?.trim() ?? "";
  if (raw === "brain") return { kind: "brain" };
  if (raw.startsWith("local:")) {
    const model = raw.slice(6).trim();
    if (model) return { kind: "local", model };
  }
  if (raw.startsWith("api:")) {
    const rest = raw.slice(4);
    const colon = rest.indexOf(":");
    const provider = (colon >= 0 ? rest.slice(0, colon) : rest).trim();
    const model = (colon >= 0 ? rest.slice(colon + 1) : "").trim();
    if (provider) return { kind: "api", provider, model };
  }
  return { kind: "same" };
}

/** Formats a composer model choice back to the stored string. */
export function formatComposerModelChoice(choice: ComposerModelChoice): string {
  switch (choice.kind) {
    case "same":
      return "";
    case "local":
      return `local:${choice.model.trim()}`;
    case "brain":
      return "brain";
    case "api":
      return `api:${choice.provider.trim()}:${choice.model.trim()}`;
  }
}

/** Debounce before requesting a composer completion: local models start quickly, remote APIs wait for a pause. */
export function composerCompletionDelay(
  ac: Partial<AutocompleteSettings> | null | undefined,
  brainLocal: boolean,
  continuing: boolean,
): number {
  const choice = parseComposerModelChoice(ac?.composerModel);
  const isRemote =
    (choice.kind === "api" && choice.provider !== "ollama" && choice.provider !== "lmstudio") ||
    (choice.kind === "brain" && !brainLocal) ||
    (choice.kind === "same" && ac?.engine === "brain" && !brainLocal);
  if (isRemote) return continuing ? 250 : 450;
  if (continuing) return 90;
  const configured = ac?.delayMilliseconds ?? 120;
  return Math.max(40, Math.min(400, configured));
}

export const autocomplete = {
  view: () => invoke<AutocompleteView>("autocomplete_view"),
  pause: (minutes: number | null) => invoke<AutocompleteView>("autocomplete_pause", { minutes }),
  resume: () => invoke<AutocompleteView>("autocomplete_resume"),
  resetStats: () => invoke<AutocompleteView>("autocomplete_reset_stats"),
  forgetSample: (sample: WritingSample) => invoke<AutocompleteView>("autocomplete_forget_sample", { sample }),
  forgetSamples: () => invoke<AutocompleteView>("autocomplete_forget_samples"),
  models: () => invoke<string[]>("autocomplete_models"),
  playground: (before: string, continuing: boolean) => invoke<PlaygroundResult | null>("autocomplete_playground", { before, continuing }),
  cancelPlayground: () => invoke<void>("autocomplete_playground_cancel"),
  composer: (before: string, continuing: boolean, situation?: ComposerSituation) =>
    invoke<PlaygroundResult | null>("autocomplete_composer", { before, continuing, situation: situation ?? null }),
  cancelComposer: () => invoke<void>("autocomplete_composer_cancel"),
  warmComposer: (before = "", situation?: ComposerSituation) =>
    invoke<void>("autocomplete_composer_warm", { before, situation: situation ?? null }),
  emoji: (text: string) => invoke<EmojiChoices | null>("autocomplete_emoji", { text }),
};

export const autocompleteEvents = {
  onStatus: (cb: (s: AutocompleteStatus) => void): Promise<UnlistenFn> =>
    listen<AutocompleteStatus>("autocomplete-status", (e) => cb(e.payload)),
  onGhost: (cb: (e: GhostEvent) => void): Promise<UnlistenFn> => listen<GhostEvent>("autocomplete-ghost", (e) => cb(e.payload)),
};

/// An app id as compared: lowercase, without ".exe" (like `normalize_app` in Rust).
export function normalizeApp(id: string): string {
  const lower = id.trim().toLowerCase();
  return lower.endsWith(".exe") ? lower.slice(0, -4) : lower;
}

/// Whether an app is off by default (terminals, code editors, password managers); `*` matches any rest.
export function offByDefault(id: string, patterns: string[]): boolean {
  const app = normalizeApp(id);
  if (!app) return false;
  return patterns.some((p) => {
    const pattern = normalizeApp(p);
    return pattern.endsWith("*") ? app.startsWith(pattern.slice(0, -1)) : app === pattern;
  });
}

/// The rule for an app, whatever spelling its id has.
export function appRule(settings: AutocompleteSettings, id: string): AppRule {
  const wanted = normalizeApp(id);
  const key = Object.keys(settings.apps).find((k) => normalizeApp(k) === wanted);
  if (!key) return { enabled: "inherit", midLine: "inherit", leaveTab: false, learn: true, instructions: "" };
  const rule = settings.apps[key];
  return { ...rule, learn: rule.learn ?? true };
}

/// The settings with an app's rule changed; a rule back at its defaults goes.
export function withAppRule(settings: AutocompleteSettings, id: string, rule: AppRule): AutocompleteSettings {
  const wanted = normalizeApp(id);
  const apps = Object.fromEntries(Object.entries(settings.apps).filter(([k]) => normalizeApp(k) !== wanted));
  const isDefault =
    rule.enabled === "inherit" && rule.midLine === "inherit" && !rule.leaveTab && rule.learn !== false && !rule.instructions.trim();
  if (!isDefault) apps[id] = rule;
  return { ...settings, apps };
}

/// The next word of a suggestion with the whitespace before it (CompletionSuggestion.nextChunk on the Mac). Without
/// attached punctuation the marks at the end of a word wait for the next press.
export function nextChunk(remaining: string, attachedPunctuation = false, trailingSpace = false): string {
  const match = /^\s*\S+/u.exec(remaining);
  if (!match) return "";
  let chunk = match[0];
  if (!attachedPunctuation) {
    const chars = Array.from(chunk);
    let last = -1;
    chars.forEach((c, i) => {
      if (/[\p{L}\p{N}]/u.test(c)) last = i;
    });
    if (last >= 0) chunk = chars.slice(0, last + 1).join("");
  }
  if (trailingSpace && remaining.slice(chunk.length).startsWith(" ")) chunk += " ";
  return chunk;
}

/** Normalizes a typed host or URL ("https://www.Mail.Google.com/mail" -> "mail.google.com"), matching Mac `cleanedSite` and Rust `clean_site`. */
export function cleanSite(text: string): string | null {
  const trimmed = text.trim();
  if (!trimmed || /[\s\u0000-\u001f]/.test(trimmed)) return null;
  let host = trimmed.toLowerCase();
  try {
    const parsed = new URL(host.includes("://") ? host : `https://${host}`);
    if (parsed.hostname) host = parsed.hostname.toLowerCase();
  } catch {
    return null;
  }
  host = host.replace(/\.$/, "");
  if (host.startsWith("www.")) host = host.slice(4);
  if (!host.includes(".") || host.startsWith(".") || host.endsWith(".") || host.includes("..") || !/^[a-z0-9.-]+$/.test(host)) {
    return null;
  }
  return host;
}

/** The rule for a website, ignoring case, scheme, path or leading "www.". */
export function siteRule(settings: AutocompleteSettings, site: string): SiteRule {
  const wanted = cleanSite(site);
  const sites = settings.sites ?? {};
  if (!wanted) return { enabled: "inherit", instructions: "" };
  const key = Object.keys(sites).find((k) => cleanSite(k) === wanted);
  if (!key) return { enabled: "inherit", instructions: "" };
  const rule = sites[key];
  return { enabled: rule.enabled ?? "inherit", instructions: rule.instructions ?? "" };
}

/** Whether autocomplete is enabled on this website (default on unless the site rule turns it off). */
export function siteEnabled(settings: AutocompleteSettings, site: string): boolean {
  return siteRule(settings, site).enabled !== "off";
}

/** Returns settings with a website's rule updated under its normalized host name. */
export function withSiteRule(settings: AutocompleteSettings, site: string, rule: SiteRule): AutocompleteSettings {
  const host = cleanSite(site);
  if (!host) return settings;
  const sites = Object.fromEntries(Object.entries(settings.sites ?? {}).filter(([k]) => cleanSite(k) !== host));
  sites[host] = { enabled: rule.enabled, instructions: rule.instructions };
  return { ...settings, sites };
}

/** Returns settings with a website's rule removed. */
export function withoutSiteRule(settings: AutocompleteSettings, site: string): AutocompleteSettings {
  const host = cleanSite(site) ?? site;
  const sites = Object.fromEntries(Object.entries(settings.sites ?? {}).filter(([k]) => (cleanSite(k) ?? k) !== host));
  return { ...settings, sites };
}
