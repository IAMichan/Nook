// Eén plek voor alle aanroepen naar de Rust-kant, getypt.
import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type {
  AppInfo, AuditEntry, ChatTerminal, Conversation, ConversationSummary, OpenLoop, PlanStep, ProviderId, ProviderInfo, Settings, StreamEvent,
} from "./types";

export const api = {
  appInfo: () => invoke<AppInfo>("app_info"),
  repairStartMenuShortcut: () => invoke<string>("repair_start_menu_shortcut"),
  getSettings: () => invoke<Settings>("get_settings"),
  saveSettings: (settings: Settings) => invoke<Settings>("save_settings", { settings }),
  providers: () => invoke<ProviderInfo[]>("providers"),
  listModels: (providerId: ProviderId) => invoke<string[]>("list_models", { providerId }),
  keyStatus: (providerId: ProviderId) => invoke<string | null>("key_status", { providerId }),
  setKey: (providerId: ProviderId, key: string) => invoke<string | null>("set_key", { providerId, key }),
  /** Sign in on OpenRouter's page instead of pasting a key; resolves with the new key, masked. */
  openrouterSignIn: () => invoke<string | null>("openrouter_sign_in"),

  nooks: (archived = false) => invoke<ConversationSummary[]>("nooks_list", { archived }),
  searchNooks: (query: string) => invoke<ConversationSummary[]>("nooks_search", { query }),
  nook: (id: string) => invoke<Conversation | null>("nook_get", { id }),
  activeNook: () => invoke<string>("nook_active"),
  newNook: () => invoke<string>("nook_new"),
  /// A new Nook that does not become the active one (a question about a selection, `SelectionAsk`).
  newNookInBackground: () => invoke<string>("nook_new_background"),
  /// `context`: the messages around a selection in a conversation, added to the hidden note (`SelectionAsk.chatNote`).
  askAboutSelection: (nookId: string, text: string, context: string | null = null) => invoke<string | null>("ask_about_selection", { nookId, text, context }),
  deleteNook: (id: string) => invoke<void>("nook_delete", { id }),
  setNookFlags: (id: string, flags: { pinned?: boolean; archived?: boolean; title?: string; unread?: boolean }) => invoke<void>("nook_set_flags", { id, ...flags }),

  ask: (nookId: string, text: string, images?: { mediaType: string; base64: string }[], attachment?: { name: string; text: string }) =>
    invoke<string | null>("ask", { nookId, text, images, attachment }),
  stop: (nookId: string) => invoke<void>("stop", { nookId }),
  queueRemove: (nookId: string, id: string) => invoke<void>("queue_remove", { nookId, id }),
  queueMove: (nookId: string, id: string, to: number) => invoke<void>("queue_move", { nookId, id, to }),
  queueSendNow: (nookId: string, id: string) => invoke<void>("queue_send_now", { nookId, id }),
  planSteps: (nookId: string, messageId: string) => invoke<PlanStep[]>("plan_steps", { nookId, messageId }),
  executePlan: (nookId: string, messageId: string, included: boolean[], inputs?: unknown[]) =>
    invoke<void>("execute_plan", { nookId, messageId, included, inputs }),
  cancelPlan: (nookId: string, messageId: string) => invoke<void>("cancel_plan", { nookId, messageId }),

  openLoops: () => invoke<OpenLoop[]>("open_loops"),
  completeLoop: (id: string) => invoke<void>("complete_loop", { id }),
  auditEntries: (query = "") => invoke<AuditEntry[]>("audit_entries", { query }),
  clearAudit: () => invoke<void>("clear_audit"),

  barExpand: (expanded: boolean, notice = false, chip = false) => invoke<void>("bar_expand", { expanded, notice, chip }),
  /** "Hide Nook when idle": hides the closed bar while it has nothing to show. */
  barVisible: (visible: boolean) => invoke<void>("bar_visible", { visible }),
  /** The connected screens by name. */
  screenNames: () => invoke<string[]>("screen_names"),
  barMoved: () => invoke<void>("bar_moved"),
  showMain: (route: string) => invoke<void>("show_main", { route }),
  takeRoute: () => invoke<string | null>("take_route"),
  takeChatTerminal: () => invoke<ChatTerminal | null>("take_chat_terminal"),
  /// Starts Ollama or LM Studio when it is installed but not running.
  startLocalBrain: (name: string) => invoke<"alreadyRunning" | "started" | "notInstalled" | "noAnswer">("start_local_brain", { name }),
  trayStatus: (waiting: number, working: number) => invoke<void>("tray_status", { waiting, working }),
  shortcutProblems: () => invoke<string[]>("shortcut_problems"),
  readAnswerImage: (source: string, base: string | null = null) => invoke<string | null>("read_answer_image", { source, base }),
};

export const events = {
  onStream: (cb: (e: StreamEvent) => void): Promise<UnlistenFn> => listen<StreamEvent>("nook-stream", (e) => cb(e.payload)),
  onNookUpdated: (cb: (id: string) => void): Promise<UnlistenFn> => listen<string>("nook-updated", (e) => cb(e.payload)),
  onSettings: (cb: (s: Settings) => void): Promise<UnlistenFn> => listen<Settings>("settings-changed", (e) => cb(e.payload)),
  onNavigate: (cb: (route: string) => void): Promise<UnlistenFn> => listen<string>("navigate", (e) => cb(e.payload)),
  onChatTerminal: (cb: (t: ChatTerminal) => void): Promise<UnlistenFn> => listen<ChatTerminal>("chat-terminal", (e) => cb(e.payload)),
  onChatBrowserOpen: (cb: (url: string) => void): Promise<UnlistenFn> => listen<string>("chat-browser-open", (e) => cb(e.payload)),
  onBarOpen: (cb: (focus: string) => void): Promise<UnlistenFn> => listen<string>("bar-open", (e) => cb(e.payload)),
  onNewNook: (cb: () => void): Promise<UnlistenFn> => listen("new-nook", () => cb()),
};
