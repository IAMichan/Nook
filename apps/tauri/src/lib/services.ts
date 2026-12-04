// De platformdiensten: muziek, stem, Flow, de Notetaker, meekijken en meedenken, Vandaag, geluiden en het schermdeel.
// Zelfde vormen als de Rust-structs (serde, camelCase).
import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type { PlannedAction } from "./types";
import { tr } from "./i18n.svelte";

export type EnergyPace = "full" | "light" | "paused";
export type EnergyReason = "displayAsleep" | "hot" | "lowPowerMode" | "busy" | "away" | "battery" | "saver";

export interface EnergyView {
  plan: { pace: EnergyPace; reasons: EnergyReason[] };
  status: string;
}

export interface QuietState {
  silent: boolean;
  excludedFromCapture: boolean;
  hidden: boolean;
  situation: { sharing: boolean; meeting: boolean };
}

export interface QuietView {
  state: QuietState;
  status: string;
}

/// The reason in a few words, as the Rust side writes it (`EnergyReason::text`). Getters, so each read is in the current
/// interface language.
export const energyReasons: Record<EnergyReason, string> = {
  get displayAsleep() { return tr("je scherm slaapt", "your screen is asleep"); },
  get hot() { return tr("je computer is warm", "your computer is warm"); },
  get lowPowerMode() { return tr("energiebesparing staat aan", "Low Power Mode is on"); },
  get busy() { return tr("je computer is druk bezig", "your computer is busy"); },
  get away() { return tr("je bent even weg", "you're away"); },
  get battery() { return tr("je computer draait op de accu", "your computer is on battery"); },
  get saver() { return tr("je koos voor Zuinig", "you chose Saver"); },
};

/// What the screen reading does right now (Settings › Assistant): off, paused and why, the windows it holds, or
/// nothing. The pause comes before the windows: held windows must not hide that nothing is read right now.
export function screenLine(enabled: boolean, windows: string[], energy: EnergyView | null): string {
  if (!enabled) return tr("Uit", "Off");
  const reason = energy?.plan.reasons[0];
  if (energy?.plan.pace === "paused" && reason) return tr("Gepauzeerd: {reason}", "Paused: {reason}", { reason: energyReasons[reason] });
  if (windows.length) return windows.slice(0, 4).join(" · ");
  return tr("niets gelezen", "nothing read");
}

export interface NowPlaying {
  app: string;
  title: string;
  artist: string;
  album: string;
  playing: boolean;
  artwork: string | null;
  position: number | null;
  duration: number | null;
  shuffle: boolean | null;
  repeat: boolean | null;
  volume: number | null;
  canSeek: boolean;
}

export interface LyricLine { at: number | null; text: string }
export interface Lyrics { lines: LyricLine[]; synced: boolean; instrumental: boolean }

/// The line being sung at `position` seconds: the last that started; -1 before the first (`lyrics::current_line`).
export function currentLyric(lines: LyricLine[], position: number): number {
  for (let i = lines.length - 1; i >= 0; i--) if (lines[i].at !== null && lines[i].at! <= position) return i;
  return -1;
}

export type SpeechEngine = "local" | "windows" | "openai" | "groq";
export type WindowCaptureTarget = "session" | "chat";

export interface ServicePrefs {
  clipboard: boolean;
  speechEngine: SpeechEngine;
  whisperModel: string;
  thinkAlongMuted: Record<string, string>;
  screenPartShortcut: string;
  windowCaptureShortcut: string;
  windowCaptureTarget: WindowCaptureTarget;
  notesShortcut: string;
  files: boolean;
  callNotes: boolean;
  recapSeen: string;
  /// Music: look up lyrics on lrclib.net (only the track's title, artist, album and length go along).
  onlineLyrics: boolean;
  /// Music: keep listening history for Recent tracks and listening stats.
  musicHistory?: boolean;
}

export interface SpotifyConnectStatus {
  connected: boolean;
  clientId: string;
  redirectUri: string;
  authorizeUrl: string | null;
  userId: string | null;
  displayName: string | null;
}

export interface WindowCaptureDelivery {
  id: string;
  target: WindowCaptureTarget;
  app: string;
  title: string;
  name: string;
  imagePath: string;
  textPath: string | null;
  imageBase64: string;
  mediaType: string;
  text: string;
  chatDescription: string;
  source: "accessibility" | "recognized";
}

export interface WindowCaptureNotice {
  level: "warning" | "error";
  message: string;
}

export interface VoiceInfo {
  whisper: string | null;
  openaiKey: boolean;
  groqKey: boolean;
  speechEngineReady: string | null;
}

export interface VoiceEvent {
  phase: "listening" | "working" | "idle" | "error";
  text: string;
  level: number;
  error: string | null;
  result: string | null;
  seconds: number;
}

export type FlowStyle = "verbatim" | "natural" | "polished";

export interface FlowSettings {
  enabled: boolean;
  key: string;
  cleanup: boolean;
  promptMode: boolean;
  translateTo: string;
  keepHistory: boolean;
  appStyles: Record<string, FlowStyle>;
}

export interface FlowEntry {
  id: string;
  date: string;
  text: string;
  app: string | null;
  words: number;
  seconds: number;
}

export interface FlowView {
  settings: FlowSettings;
  dictionary: string;
  history: FlowEntry[];
  words: number;
  wordsPerMinute: number;
  minutesSaved: number;
  streak: number;
}

export type NoteStatus = "recording" | "processing" | "ready" | "failed";

export interface NoteSummary {
  id: string;
  title: string;
  start: string;
  minutes: number;
  status: NoteStatus;
  summary: string | null;
  todos: number;
  error: string | null;
}

export interface NoteLive {
  recording: boolean;
  seconds: number;
  level: number;
  lines: number;
  last: string;
  systemAudio: boolean;
  problem: string | null;
}

export interface Nudge {
  id: string;
  line: string;
  body: string;
  app: string;
  window: string;
  actions: PlannedAction[];
  steps: string[];
  offers: string[];
  date: number;
}

export interface TodayItem {
  id: string;
  kind: "nudge" | "recording" | "note" | "recap";
  title: string;
  subtitle: string;
  action: string;
}

export interface WeekSummary {
  start: string;
  activeSeconds: number;
  sessions: number;
  prompts: number;
  commands: number;
  edits: number;
  linesAdded: number;
  linesRemoved: number;
  allowed: number;
  denied: number;
  questions: number;
  topProject: string | null;
  topAgent: string | null;
  busiestDay: string | null;
  busiestSeconds: number;
}

export interface RecapView {
  label: string;
  summary: WeekSummary;
  duration: string;
  busiest: string | null;
}

export interface ScreenStatus {
  available: boolean;
  status: string;
  windows: string[];
  displays: number;
}

export const services = {
  prefs: () => invoke<ServicePrefs>("services_prefs"),
  savePrefs: (prefs: ServicePrefs) => invoke<ServicePrefs>("save_services_prefs", { prefs }),
  voiceInfo: () => invoke<VoiceInfo>("voice_info"),

  nowPlaying: () => invoke<NowPlaying | null>("now_playing"),
  /// Lyrics for a track from lrclib.net; null when online lyrics are off or none were found.
  lyrics: (info: NowPlaying) =>
    invoke<Lyrics | null>("music_lyrics", { title: info.title, artist: info.artist, album: info.album, duration: info.duration }),
  spotifyStatus: () => invoke<SpotifyConnectStatus>("music_spotify_status"),
  spotifyConnect: (opts: { clientId?: string | null; redirectUri?: string | null; callbackCode?: string | null }) =>
    invoke<SpotifyConnectStatus>("music_spotify_connect", {
      clientId: opts.clientId ?? null,
      redirectUri: opts.redirectUri ?? null,
      callbackCode: opts.callbackCode ?? null,
    }),
  spotifyDisconnect: () => invoke<SpotifyConnectStatus>("music_spotify_disconnect"),
  clearMusicHistory: () => invoke<unknown>("music_history_stats", { period: null, clear: true }),
  media: (action: "playPause" | "next" | "previous") => invoke<void>("media_command", { action }),
  seek: (seconds: number) => invoke<void>("media_seek", { seconds }),
  shuffle: (on: boolean) => invoke<void>("media_shuffle", { on }),
  repeat: (on: boolean) => invoke<void>("media_repeat", { on }),
  volume: (percent: number) => invoke<void>("media_volume", { percent }),

  voiceStart: () => invoke<void>("voice_start"),
  voiceFinish: () => invoke<void>("voice_finish"),
  voiceCancel: () => invoke<void>("voice_cancel"),
  composerDictationStart: () => invoke<void>("composer_dictation_start"),
  composerDictationFinish: () => invoke<void>("composer_dictation_finish"),
  composerDictationCancel: () => invoke<void>("composer_dictation_cancel"),
  voiceFollow: (nookId: string, messageId: string) => invoke<void>("voice_follow", { nookId, messageId }),
  speak: (text: string) => invoke<void>("speak_text", { text }),
  speakStop: () => invoke<void>("speak_stop"),

  flowView: () => invoke<FlowView>("flow_view"),
  saveFlowSettings: (settings: FlowSettings) => invoke<void>("save_flow_settings", { settings }),
  saveFlowDictionary: (text: string) => invoke<void>("save_flow_dictionary", { text }),
  clearFlowHistory: () => invoke<void>("flow_clear_history"),
  flowCancel: () => invoke<void>("flow_cancel"),
  flowHandsFree: () => invoke<void>("flow_hands_free"),

  notes: () => invoke<NoteSummary[]>("notes_list"),
  noteMarkdown: (id: string) => invoke<string | null>("note_markdown", { id }),
  deleteNote: (id: string) => invoke<void>("note_delete", { id }),
  toggleNote: () => invoke<void>("note_toggle"),
  noteLive: () => invoke<NoteLive>("note_live"),

  lookAlong: () => invoke<void>("look_along"),
  nudge: () => invoke<Nudge | null>("nudge_current"),
  answerNudge: (id: string, answer: "yes" | "open" | "no" | "mute" | "later") => invoke<void>("nudge_answer", { id, answer }),
  asideExpand: (large: boolean) => invoke<void>("aside_expand", { large }),
  asideHide: () => invoke<void>("aside_hide"),
  asideShow: () => invoke<void>("aside_show"),
  screenStatus: () => invoke<ScreenStatus>("screen_status"),
  /** Forgets every window's text Nook read (Settings › Privacy › Screen text). */
  screenForget: () => invoke<void>("screen_forget"),
  energyStatus: () => invoke<EnergyView>("energy_status"),
  /// `watching`: Settings shows the line, so the situation is read even with "change nothing" for both.
  quietStatus: (watching: boolean) => invoke<QuietView>("quiet_status", { watching }),

  partBegin: () => invoke<void>("screen_part_begin"),
  partImage: () => invoke<string | null>("screen_part_image"),
  partState: () =>
    invoke<{ image: string; width: number; height: number; targetApp: string | null } | null>("screen_part_state"),
  partFinish: (
    x: number,
    y: number,
    w: number,
    h: number,
    copy: boolean,
    options?: { action?: "ask" | "copy" | "paste"; annotatedPng?: string | null },
  ) =>
    invoke<void>("screen_part_finish", {
      x,
      y,
      w,
      h,
      copy,
      action: options?.action ?? null,
      annotatedPng: options?.annotatedPng ?? null,
    }),
  partCancel: () => invoke<void>("screen_part_cancel"),

  windowCaptureNow: () => invoke<void>("window_capture_now"),
  windowCaptureTake: (target?: WindowCaptureTarget) =>
    invoke<WindowCaptureDelivery | null>("window_capture_take", { target: target ?? null }),

  windowAttachMove: (x: number, y: number) =>
    invoke<{ id: string; app: string; title: string; bounds: { x: number; y: number; width: number; height: number } } | null>(
      "window_attach_move",
      { x, y },
    ),
  windowAttachEnd: (x: number, y: number) => invoke<void>("window_attach_end", { x, y }),
  windowAttachCancel: () => invoke<void>("window_attach_cancel"),

  today: () => invoke<TodayItem[]>("today_items"),
  recap: () => invoke<RecapView>("recap_view"),
  soundFile: (name: string, choice?: string) => invoke<string | null>("sound_file", { name, choice: choice ?? null }),
  /** The system's sounds a moment can play, and the moments with a file of your own in the Sounds folder. */
  systemSounds: () => invoke<{ system: string[]; custom: string[] }>("system_sounds"),
  openSoundsFolder: () => invoke<string>("open_sounds_folder"),
};

export const serviceEvents = {
  onNowPlaying: (cb: (n: NowPlaying | null) => void): Promise<UnlistenFn> => listen<NowPlaying | null>("now-playing", (e) => cb(e.payload)),
  onVoice: (cb: (e: VoiceEvent) => void): Promise<UnlistenFn> => listen<VoiceEvent>("voice-state", (e) => cb(e.payload)),
  onComposerDictation: (cb: (e: VoiceEvent) => void): Promise<UnlistenFn> =>
    listen<VoiceEvent>("composer-dictation-state", (e) => cb(e.payload)),
  onFlow: (cb: (e: VoiceEvent) => void): Promise<UnlistenFn> => listen<VoiceEvent>("flow-state", (e) => cb(e.payload)),
  onNudge: (cb: (n: Nudge | null) => void): Promise<UnlistenFn> => listen<Nudge | null>("nudge", (e) => cb(e.payload)),
  onNoteLive: (cb: (n: NoteLive) => void): Promise<UnlistenFn> => listen<NoteLive>("note-live", (e) => cb(e.payload)),
  onEnergy: (cb: (v: EnergyView) => void): Promise<UnlistenFn> => listen<EnergyView>("energy-plan", (e) => cb(e.payload)),
  onQuiet: (cb: (s: QuietState) => void): Promise<UnlistenFn> => listen<QuietState>("quiet-changed", (e) => cb(e.payload)),
  onAttachImage: (cb: (img: { mediaType: string; base64: string }) => void): Promise<UnlistenFn> =>
    listen<{ mediaType: string; base64: string }>("attach-image", (e) => cb(e.payload)),
  onWindowCapture: (cb: (delivery: WindowCaptureDelivery) => void): Promise<UnlistenFn> =>
    listen<WindowCaptureDelivery>("window-capture", (e) => cb(e.payload)),
  onWindowCaptureNotice: (cb: (notice: WindowCaptureNotice) => void): Promise<UnlistenFn> =>
    listen<WindowCaptureNotice>("window-capture-notice", (e) => cb(e.payload)),
};

/// 75 → "1:15".
export function clock(seconds: number): string {
  const s = Math.max(0, Math.floor(seconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const r = String(s % 60).padStart(2, "0");
  return h ? `${h}:${String(m).padStart(2, "0")}:${r}` : `${m}:${r}`;
}

/// Waar het nummer nu is: de laatst gemelde positie plus de tijd sindsdien, als het speelt.
export function estimatedPosition(info: NowPlaying, since: number, now: number): number {
  const base = info.position ?? 0;
  if (!info.playing) return base;
  const estimate = base + Math.max(0, (now - since) / 1000);
  return info.duration ? Math.min(info.duration, estimate) : estimate;
}
