import { describe, expect, it } from "vitest";
import catalogSource from "../../core/src/settings_catalog.rs?raw";
import settingsViewSource from "../views/Settings.svelte?raw";
import { settingsSections, type SettingsSectionId } from "./settings-pages";
import { SETTINGS_INDEX, parseSettingsRoute, resolveHighlightTitle } from "./settings-search.svelte";

const views = import.meta.glob("../views/settings/*.svelte", { query: "?raw", import: "default", eager: true }) as Record<string, string>;

function viewSource(file: string): string {
  const key = `../views/settings/${file}`;
  const content = views[key];
  if (!content) throw new Error(`Missing Settings view: ${key}`);
  return content;
}

/**
 * True when `source` contains the save binding. A binding ending in `:` (for example `saveSettings({ showBar:`)
 * also matches the shorthand forms `saveSettings({ showBar })` and `saveSettings({ showBar, ... })`.
 */
function hasBinding(source: string, binding: string): boolean {
  if (!binding.endsWith(":")) return source.includes(binding);
  const escaped = binding.slice(0, -1).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`${escaped}\\s*[:,}]`).test(source);
}

/** Decodes a Rust string literal inside `settings_catalog.rs` (including `\u{...}` and `\"`). */
function decodeRustString(raw: string): string {
  return raw
    .replace(/\\u\{([0-9a-fA-F]+)\}/g, (_, hex: string) => String.fromCodePoint(parseInt(hex, 16)))
    .replace(/\\"/g, "\"")
    .replace(/\\\\/g, "\\");
}

interface ParsedItem {
  id: string;
  section: string;
  highlight: string | null;
}

/** Parses `pub const ENTRIES: &[Entry] = &[ ... ];` from `core/src/settings_catalog.rs`. */
function parseCatalogEntries(): ParsedItem[] {
  const start = catalogSource.indexOf("pub const ENTRIES: &[Entry] = &[");
  if (start < 0) throw new Error("ENTRIES block not found in settings_catalog.rs");
  const end = catalogSource.indexOf("];", start);
  const block = catalogSource.slice(start, end);
  const entries: ParsedItem[] = [];
  const pattern = /Entry\s*\{[\s\S]*?id:\s*"([^"]+)"[\s\S]*?section:\s*"([^"]+)"[\s\S]*?highlight:\s*(None|Some\("((?:[^"\\]|\\.)*)"\))[\s\S]*?\}/g;
  for (const match of block.matchAll(pattern)) {
    entries.push({ id: match[1], section: match[2], highlight: match[4] ? decodeRustString(match[4]) : null });
  }
  return entries;
}

/** Parses `pub const LOCKED: &[Locked] = &[ ... ];` from `core/src/settings_catalog.rs`. */
function parseLockedEntries(): ParsedItem[] {
  const start = catalogSource.indexOf("pub const LOCKED: &[Locked] = &[");
  if (start < 0) throw new Error("LOCKED block not found in settings_catalog.rs");
  const end = catalogSource.indexOf("];", start);
  const block = catalogSource.slice(start, end);
  const items: ParsedItem[] = [];
  const pattern = /Locked\s*\{[\s\S]*?id:\s*"([^"]+)"[\s\S]*?section:\s*"([^"]+)"[\s\S]*?highlight:\s*(None|Some\("((?:[^"\\]|\\.)*)"\))[\s\S]*?\}/g;
  for (const match of block.matchAll(pattern)) {
    items.push({ id: match[1], section: match[2], highlight: match[4] ? decodeRustString(match[4]) : null });
  }
  return items;
}

/** Parses `pub const SECTIONS: &[&str] = &[ ... ];` from `core/src/settings_catalog.rs`. */
function parseCatalogSections(): string[] {
  const start = catalogSource.indexOf("pub const SECTIONS: &[&str] = &[");
  if (start < 0) throw new Error("SECTIONS block not found in settings_catalog.rs");
  const end = catalogSource.indexOf("];", start);
  const block = catalogSource.slice(start, end);
  return [...block.matchAll(/"([^"]+)"/g)].map((m) => m[1]);
}

/**
 * Every BR-20 / BR-68 catalog entry and the exact Settings UI view + save binding that renders the same key (UI-12).
 * Adding a new key to `core/src/settings_catalog.rs` requires adding its UI binding here so the chat and coding agents
 * can never change a setting that does not exist in the Settings UI under the same section.
 */
const UI_BINDINGS: Record<string, { section: SettingsSectionId; view: string; binding: string }> = {
  app_language: { section: "general", view: "General.svelte", binding: "saveSettings({ appLanguage:" },
  answer_language: { section: "general", view: "General.svelte", binding: "saveSettings({ language:" },
  nook_style: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ nookLook:" },
  theme: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ theme:" },
  bar_placement: { section: "notch", view: "Notch.svelte", binding: "saveSettings({ placement:" },
  show_bar: { section: "notch", view: "Notch.svelte", binding: "saveSettings({ showBar:" },
  bar_on_all_screens: { section: "notch", view: "Notch.svelte", binding: "saveSettings({ barOnAllScreens:" },
  hide_when_idle: { section: "notch", view: "Notch.svelte", binding: "saveSettings({ hideWhenIdle:" },
  open_on_hover: { section: "notch", view: "Notch.svelte", binding: "saveSettings({ openOnHover:" },
  open_window_at_launch: { section: "notch", view: "Notch.svelte", binding: "saveSettings({ openWindowAtLaunch:" },
  energy_mode: { section: "maintenance", view: "Energy.svelte", binding: "saveSettings({ energyMode:" },
  web_search: { section: "assistant", view: "Assistant.svelte", binding: "saveSettings({ webSearch:" },
  think_along: { section: "assistant", view: "Assistant.svelte", binding: "saveSettings({ autoWatch:" },
  track_screens: { section: "assistant", view: "Assistant.svelte", binding: "saveSettings({ liveScreen:" },
  screens_with_every_question: { section: "assistant", view: "Assistant.svelte", binding: "saveSettings({ screenWithEveryQuestion:" },
  speak_answers: { section: "sound", view: "Voice.svelte", binding: "saveSettings({ speakAnswers:" },
  wake_word: { section: "sound", view: "Voice.svelte", binding: "saveSettings({ wakeWord:" },
  dictation: { section: "dictation", view: "Voice.svelte", binding: "saveFlow({ enabled:" },
  agent_sounds: { section: "sound", view: "Voice.svelte", binding: "saveSettings({ sounds:" },
  notices_agents: { section: "notifications", view: "Voice.svelte", binding: '{ id: "agents"' },
  notices_chats: { section: "notifications", view: "Voice.svelte", binding: '{ id: "chats"' },
  notices_nook: { section: "notifications", view: "Voice.svelte", binding: '{ id: "nook"' },
  notices_suggestions: { section: "notifications", view: "Voice.svelte", binding: '{ id: "suggestions"' },
  use_memory: { section: "memory", view: "Memory.svelte", binding: "saveSettings({ useMemory:" },
  learn_from_chats: { section: "memory", view: "Memory.svelte", binding: "saveSettings({ learnFromChats:" },
  online_lyrics: { section: "connections", view: "Accounts.svelte", binding: "onlineLyrics:" },
  // Appearance
  density: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ density:" },
  diff_colors: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ diffColors:" },
  render_math: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ renderMath:" },
  rich_composer: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ richComposer:" },
  buddy_moments: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ buddyMoments:" },
  buddy_tone: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ buddyTone:" },
  birthday: { section: "appearance", view: "Appearance.svelte", binding: "saveSettings({ birthday:" },
  // Meetings and screen sharing
  quiet_while_sharing: { section: "notch", view: "Voice.svelte", binding: "saveSettings({ quietWhileSharing:" },
  quiet_in_meetings: { section: "notch", view: "Voice.svelte", binding: "saveSettings({ quietInMeetings:" },
  quiet_use_calendar: { section: "notch", view: "Voice.svelte", binding: "saveSettings({ quietUseCalendar:" },
  hide_from_captures: { section: "notch", view: "Voice.svelte", binding: "saveSettings({ hideFromCaptures:" },
  show_in_screenshots: { section: "notch", view: "Voice.svelte", binding: "saveSettings({ showInScreenshots:" },
  quiet_while_watching: { section: "notifications", view: "Voice.svelte", binding: "setRules({ quietWhileWatching:" },
  // Assistant, Brain, Connections
  selection_ask: { section: "assistant", view: "Assistant.svelte", binding: "saveSettings({ selectionAsk:" },
  suggest_chat_actions: { section: "autocomplete", view: "Autocomplete.svelte", binding: "saveSettings({ suggestChatActions:" },
  evidence_first: { section: "brain", view: "Brain.svelte", binding: "saveSettings({ evidenceFirst:" },
  check_answers: { section: "brain", view: "Brain.svelte", binding: "saveSettings({ checkAnswers:" },
  music_history: { section: "connections", view: "MusicConnectionSection.svelte", binding: "prefs.musicHistory" },
  // Autocomplete and dictation
  autocomplete: { section: "autocomplete", view: "Autocomplete.svelte", binding: "save({ enabled:" },
  autocomplete_max_words: { section: "autocomplete", view: "Autocomplete.svelte", binding: "save({ maxWords:" },
  autocomplete_mid_line: { section: "autocomplete", view: "Autocomplete.svelte", binding: "save({ midLine:" },
  autocomplete_menu_bar_count: { section: "autocomplete", view: "Autocomplete.svelte", binding: "save({ menuBarCount:" },
  composer_suggestions: { section: "autocomplete", view: "Autocomplete.svelte", binding: "save({ composerSuggestions:" },
  autocomplete_learn: { section: "autocompleteStyle", view: "Autocomplete.svelte", binding: "save({ learn:" },
  autocomplete_emoji: { section: "autocompleteStyle", view: "Autocomplete.svelte", binding: "save({ emoji:" },
  dictation_cleanup: { section: "dictation", view: "Voice.svelte", binding: "saveFlow({ cleanup:" },
  dictation_prompt_mode: { section: "dictation", view: "Voice.svelte", binding: "saveFlow({ promptMode:" },
  dictation_history: { section: "dictation", view: "Voice.svelte", binding: "saveFlow({ keepHistory:" },
  // Coding agents and sessions
  default_agent: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "bind:value={s.defaultProvider}" },
  default_mode: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "bind:value={s.defaultMode}" },
  default_isolation: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "bind:value={s.defaultIsolation}" },
  online_model_list: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "s!.onlineModelList =" },
  steer_by_default: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "bind:checked={s.steerByDefault}" },
  max_working_sessions: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "s!.maxWorkingSessions =" },
  timeline_detail: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "s!.timelineDetail =" },
  screen_reader_announcements: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "s!.screenReaderAnnouncements =" },
  auto_titles: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "bind:checked={automation.settings.autoTitles}" },
  suggest_next_prompt: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "s.suggestNextPrompt =" },
  auto_archive_days: { section: "sessions", view: "AgentsWorkspace.svelte", binding: "bind:value={s.autoArchiveDays}" },
  opencode_server: { section: "agents", view: "Agents.svelte", binding: "wsSettings.openCodeServer =" },
  show_cost: { section: "usage", view: "AgentsUsage.svelte", binding: "showCost:" },
  idle_compaction: { section: "usage", view: "TokenSettingsSection.svelte", binding: "idleCompaction:" },
  auto_compact_tokens: { section: "usage", view: "TokenSettingsSection.svelte", binding: "autoCompactTokens:" },
  provider_traffic_log: { section: "maintenance", view: "Maintenance.svelte", binding: "keepTraffic:" },
  // Projects, worktrees and pull requests
  branch_prefix: { section: "worktrees", view: "Worktrees.svelte", binding: "ws!.branchPrefix =" },
  fast_worktrees: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ fastWorktrees:" },
  worktree_submodules: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ submodules:" },
  auto_pull_default_branch: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ autoPullDefaultBranch:" },
  clone_host_layout: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ cloneHostLayout:" },
  worktree_cleanup_on_merge: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ cleanupOnMerge:" },
  worktree_cleanup_days: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ cleanupSettledDays:" },
  worktree_cleanup_inactive_days: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ cleanupInactiveDays:" },
  worktree_cleanup_unchanged: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ cleanupUnchanged:" },
  worktree_cleanup_on_delete: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ cleanupOnDelete:" },
  worktree_keep_when: { section: "worktrees", view: "Worktrees.svelte", binding: "saveRules({ keepWhen:" },
  commit_style: { section: "pullRequests", view: "PullRequests.svelte", binding: "saveWs({ commitStyle:" },
  no_agent_credits: { section: "pullRequests", view: "PullRequests.svelte", binding: "saveWs({ noAgentCredits:" },
  strip_agent_credits: { section: "pullRequests", view: "PullRequests.svelte", binding: "saveWs({ stripAgentCredits:" },
  browser_sign_in: { section: "openIn", view: "OpenIn.svelte", binding: "s!.browserSignInPolicy =" },
};

describe("Settings catalog UI parity (UI-12, BR-68)", () => {
  it("exposes every Settings subject from settings-pages.ts in open_settings", () => {
    expect(parseCatalogSections()).toEqual([...settingsSections]);
  });

  it("maps every BR-68 catalog entry to a real Settings UI row in the same section", () => {
    const entries = parseCatalogEntries();
    expect(entries.length).toBeGreaterThanOrEqual(85);
    expect(entries.map((e) => e.id).sort()).toEqual(Object.keys(UI_BINDINGS).sort());

    for (const entry of entries) {
      const ui = UI_BINDINGS[entry.id];
      expect(ui, `missing UI binding for ${entry.id}`).toBeDefined();
      expect(entry.section, `${entry.id} section`).toBe(ui.section);
      expect(settingsSections).toContain(entry.section);
      expect(hasBinding(viewSource(ui.view), ui.binding), `${entry.id} in ${ui.view}: ${ui.binding}`).toBe(true);
    }

    // Embedded sub-components live inside the section's top-level view.
    expect(viewSource("Maintenance.svelte")).toContain("<Energy");
    expect(settingsViewSource).toContain("maintenance: { component: Maintenance }");
    expect(viewSource("AgentsUsage.svelte")).toContain("<TokenSettingsSection");
    expect(viewSource("Notch.svelte")).toContain("<Voice");
    expect(viewSource("Accounts.svelte")).toContain("<MusicConnectionSection");
    expect(viewSource("AgentsWorkspace.svelte")).toContain("<OpenIn");
  });

  it("wires every catalog highlight title to a real SETTINGS_INDEX row in the same section", () => {
    const entries = parseCatalogEntries();
    const locked = parseLockedEntries();
    expect(locked.length).toBeGreaterThanOrEqual(16);

    const entryIds = new Set(entries.map((e) => e.id));
    for (const item of locked) {
      expect(entryIds.has(item.id), `locked ${item.id} overlaps ENTRIES`).toBe(false);
    }

    for (const item of [...entries, ...locked]) {
      if (!item.highlight) continue;
      const found = SETTINGS_INDEX.some(([, en, sec]) => en === item.highlight && sec === item.section);
      expect(found, `${item.id}: highlight "${item.highlight}" missing from SETTINGS_INDEX under "${item.section}"`).toBe(true);
    }
  });

  it("parses open_settings routes with optional #highlight fragments", () => {
    expect(parseSettingsRoute("settings:worktrees#Branch%20prefix")).toEqual({
      section: "worktrees",
      highlight: "Branch prefix",
    });
    expect(parseSettingsRoute("settings:privacy")).toEqual({
      section: "privacy",
      highlight: null,
    });
    expect(resolveHighlightTitle("Branch prefix", "worktrees")).toBeTruthy();
  });
});
