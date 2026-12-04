//! The settings Nook's chat and coding agents may read and change (`SettingsCatalog` on the Mac), how a value said in
//! words ("aan", "off", "zwevend", "Engels", "never") becomes one the setting takes, and reading and writing them on
//! [`CatalogState`] (wrapping [`Settings`], [`WorkspaceSettings`], [`AutomationSettings`], [`FlowSettings`], and
//! [`ServicePrefs`]). The app's `tools::settings` offers `get_settings`, `change_setting`, and `open_settings`; coding
//! agents reach the same catalog through `nook_use`, always behind the user's click and undoable.
//!
//! Left out on purpose, as on the Mac: anything that lets Nook or an agent act without asking (small things right away,
//! permission modes, the tools agents get, scheduled tasks), or that sends more out of the computer (the brain, its
//! provider, the sources kept on this computer, public webhooks). Those stay a click in Settings; [`LOCKED`] lists them
//! so their value and place can still be read.

use regex::Regex;

use crate::brain::sources;
use crate::services::energy::EnergyMode;
use crate::services::flow::FlowSettings;
use crate::services::notice_rules::{NoticeSource, NoticeStyle};
use crate::services::prefs::ServicePrefs;
use crate::services::quiet::QuietBehavior;
use crate::settings::{NookLook, Settings};
use crate::workspace::commit_style::CommitStyle;
use crate::workspace::models::{normalized_branch_prefix, ExecutionMode, IsolationMode, PermissionPolicy, RunProvider};
use crate::workspace::scheduler::AutomationSettings;
use crate::workspace::settings::{normalize_browser_sign_in_policy, WorkspaceSettings};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    Toggle,
    Choice(&'static [&'static str]),
    /// A short value without spaces that must match the regular expression (a branch prefix, a date).
    Text(&'static str),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub id: &'static str,
    pub kind: Kind,
    /// The Settings subject it lives in (`settingsSections` in `src/lib/settings-pages.ts`).
    pub section: &'static str,
    /// What it does, for the model.
    pub about: &'static str,
    /// The English row title in `SETTINGS_INDEX` (`src/lib/settings-search.svelte.ts`) so `open_settings` can light it
    /// up; `None` when the row has no highlightable title.
    pub highlight: Option<&'static str>,
}

/// A setting the chat and agents may read but never change: the user sets it by hand in Settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Locked {
    pub id: &'static str,
    /// The Settings subject it lives in (`settingsSections` in `src/lib/settings-pages.ts`).
    pub section: &'static str,
    /// What it does, for the model.
    pub about: &'static str,
    /// The English row title in `SETTINGS_INDEX` (`src/lib/settings-search.svelte.ts`) so `open_settings` can light it
    /// up; `None` when the row has no highlightable title.
    pub highlight: Option<&'static str>,
}

/// Which Settings page a subject lives on, with its English name and subtitle as Settings shows them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PageInfo {
    pub id: &'static str,
    pub host: &'static str,
    pub title: &'static str,
    pub subtitle: &'static str,
}

/// Which backing store persists a changeable setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Storage {
    Settings,
    Workspace,
    Automation,
    Flow,
    ServicePrefs,
}

/// All settings backing stores together so `settings_catalog` stays pure and testable without Tauri state.
#[derive(Debug, Clone, Default)]
pub struct CatalogState {
    pub settings: Settings,
    pub workspace: WorkspaceSettings,
    pub automation: AutomationSettings,
    pub flow: FlowSettings,
    pub prefs: ServicePrefs,
    /// Trusted `nook.json` command counts per project folder name, sorted (`ProjectScriptTrust::project_counts`).
    pub trusted_projects: Vec<(String, usize)>,
}

/// Legacy subset of `Services`-backed settings for backward-compatible callers (`current_with`, `apply_with`,
/// `overview_with`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Extras {
    pub dictation: bool,
    pub online_lyrics: bool,
}

const LANGUAGES: &[&str] = &["en", "nl", "de", "fr", "es"];
const ANSWER_LANGUAGES: &[&str] = &["en", "nl", "de", "fr", "es", "auto"];
const NOTICE_STYLES: &[&str] = &["card", "strip", "system", "off"];
const MAX_WORDS: &[&str] = &["1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20"];
const AGENTS: &[&str] = &["claude", "codex", "gemini", "opencode", "cursor", "grok", "antigravity", "acp", "pi"];
const WORKTREE_CLEANUP_DAYS: &[&str] = &["0", "3", "7", "30"];
const BIRTHDAY_PATTERN: &str = r"^((0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01]))?$";
const BRANCH_PREFIX_PATTERN: &str = r"^[A-Za-z0-9._-]{0,40}$";

pub const ENTRIES: &[Entry] = &[
    Entry {
        id: "app_language",
        kind: Kind::Choice(LANGUAGES),
        section: "general",
        about: "Language of Nook's own screens and buttons.",
        highlight: Some("App language"),
    },
    Entry {
        id: "answer_language",
        kind: Kind::Choice(ANSWER_LANGUAGES),
        section: "general",
        about: "Language Nook answers in; auto is the language of the question.",
        highlight: Some("Answer language"),
    },
    Entry {
        id: "nook_style",
        kind: Kind::Choice(&["minimal", "classic", "playful"]),
        section: "appearance",
        about: "How Nook's face looks: minimal (dots, no mouth), classic (the usual look) or playful (round eyes, a talking mouth).",
        highlight: Some("Style"),
    },
    Entry {
        id: "theme",
        kind: Kind::Choice(&["system", "light", "dark"]),
        section: "appearance",
        about: "The windows' look: follow the system, light or dark.",
        highlight: Some("Appearance"),
    },
    Entry {
        id: "bar_placement",
        kind: Kind::Choice(&["top", "floating"]),
        section: "notch",
        about: "Nook's bar at the top of the screen, or floating anywhere on screen.",
        highlight: Some("Position"),
    },
    Entry {
        id: "show_bar",
        kind: Kind::Toggle,
        section: "notch",
        about: "Show Nook in the bar; off keeps him out of sight until opened with a shortcut or from the tray.",
        highlight: Some("Nook in the bar"),
    },
    Entry {
        id: "bar_on_all_screens",
        kind: Kind::Toggle,
        section: "notch",
        about: "Show the bar on every connected screen.",
        highlight: Some("Show Nook on every screen"),
    },
    Entry {
        id: "hide_when_idle",
        kind: Kind::Toggle,
        section: "notch",
        about: "Hide Nook's bar when there is nothing to show.",
        highlight: Some("Hide Nook when idle"),
    },
    Entry {
        id: "open_on_hover",
        kind: Kind::Toggle,
        section: "notch",
        about: "Open the panel when the pointer rests on the bar.",
        highlight: Some("Open panel when hovering over the bar"),
    },
    Entry {
        id: "open_window_at_launch",
        kind: Kind::Toggle,
        section: "notch",
        about: "Open the main window every time Nook starts.",
        highlight: Some("Open the main window when Nook starts"),
    },
    Entry {
        id: "energy_mode",
        kind: Kind::Choice(&["automatic", "saver", "full"]),
        section: "maintenance",
        about: "How much Nook does by himself on battery or a busy computer: automatic (steps back when needed), saver (always light) or full (never slows down).",
        highlight: Some("Energy"),
    },
    Entry {
        id: "web_search",
        kind: Kind::Toggle,
        section: "assistant",
        about: "Search the web when a question needs it.",
        highlight: Some("Search the web when needed"),
    },
    Entry {
        id: "think_along",
        kind: Kind::Toggle,
        section: "assistant",
        about: "Proactive suggestions while the user works.",
        highlight: Some("Suggest ideas while I work"),
    },
    Entry {
        id: "track_screens",
        kind: Kind::Toggle,
        section: "assistant",
        about: "Read the text of the windows on screen, on this computer, so answers are ready at once.",
        highlight: Some("Track all my screens"),
    },
    Entry {
        id: "screens_with_every_question",
        kind: Kind::Toggle,
        section: "assistant",
        about: "Use the screens with every question, not only when the user points at something.",
        highlight: Some("Use my screens with every question"),
    },
    Entry {
        id: "speak_answers",
        kind: Kind::Toggle,
        section: "sound",
        about: "Read answers aloud after a spoken question.",
        highlight: Some("Read answers aloud when I speak"),
    },
    Entry {
        id: "wake_word",
        kind: Kind::Toggle,
        section: "sound",
        about: "Listen for \"Hey Nook\".",
        highlight: Some("Listen for \u{201c}Hey Nook\u{201d}"),
    },
    Entry {
        id: "dictation",
        kind: Kind::Toggle,
        section: "dictation",
        about: "Dictate anywhere by holding a key.",
        highlight: Some("Turn on dictation"),
    },
    Entry {
        id: "agent_sounds",
        kind: Kind::Toggle,
        section: "sound",
        about: "A sound when an agent waits or is done.",
        highlight: Some("Sound when an agent is waiting or finished"),
    },
    Entry {
        id: "notices_agents",
        kind: Kind::Choice(NOTICE_STYLES),
        section: "notifications",
        about: "How a coding agent that is done, failed or waits shows: a card, one line, a system notification, or only in the list. Permission requests always reach the user.",
        highlight: Some("How notifications show"),
    },
    Entry {
        id: "notices_chats",
        kind: Kind::Choice(NOTICE_STYLES),
        section: "notifications",
        about: "How a new chat message shows: a card with an answer field, one line, a system notification, or only in the list.",
        highlight: Some("How notifications show"),
    },
    Entry {
        id: "notices_nook",
        kind: Kind::Choice(NOTICE_STYLES),
        section: "notifications",
        about: "How Nook's own notices show (an answer that finished in the background, call notes that are ready).",
        highlight: Some("How notifications show"),
    },
    Entry {
        id: "notices_suggestions",
        kind: Kind::Choice(NOTICE_STYLES),
        section: "notifications",
        about: "How a Think Along suggestion shows: its card, one line that opens it, a system notification, or only in the list.",
        highlight: Some("How notifications show"),
    },
    Entry {
        id: "use_memory",
        kind: Kind::Toggle,
        section: "memory",
        about: "Use what Nook remembers with every question.",
        highlight: Some("Use my memory"),
    },
    Entry {
        id: "learn_from_chats",
        kind: Kind::Toggle,
        section: "memory",
        about: "Let Nook learn from conversations by itself.",
        highlight: Some("Learn by itself"),
    },
    Entry {
        id: "online_lyrics",
        kind: Kind::Toggle,
        section: "connections",
        about: "Look up song lyrics online.",
        highlight: Some("Look up lyrics online"),
    },
    // Appearance
    Entry {
        id: "density",
        kind: Kind::Choice(&["compact", "comfortable", "spacious"]),
        section: "appearance",
        about: "How much room text and rows get: compact fits more, spacious reads easier.",
        highlight: Some("Density"),
    },
    Entry {
        id: "diff_colors",
        kind: Kind::Choice(&["redGreen", "blueOrange"]),
        section: "appearance",
        about: "Colors of added and removed lines in diffs; blueOrange suits red-green color blindness.",
        highlight: Some("Diff colors"),
    },
    Entry {
        id: "render_math",
        kind: Kind::Toggle,
        section: "appearance",
        about: "Typeset TeX math in answers and Markdown previews.",
        highlight: Some("Render math"),
    },
    Entry {
        id: "rich_composer",
        kind: Kind::Toggle,
        section: "appearance",
        about: "Show Markdown styled in the session composer while typing.",
        highlight: Some("Style Markdown as you type"),
    },
    Entry {
        id: "buddy_moments",
        kind: Kind::Toggle,
        section: "appearance",
        about: "Nook shares small moments by himself: good morning, welcome back, time for a break.",
        highlight: Some("Little moments"),
    },
    Entry {
        id: "buddy_tone",
        kind: Kind::Choice(&["calm", "warm", "playful"]),
        section: "appearance",
        about: "How playful Nook's words are in those moments.",
        highlight: Some("Nook as a buddy"),
    },
    Entry {
        id: "birthday",
        kind: Kind::Text(BIRTHDAY_PATTERN),
        section: "appearance",
        about: "The user's birthday as MM-dd (empty for none): Nook wears a party hat and congratulates.",
        highlight: Some("Your birthday"),
    },
    // Meetings and screen sharing
    Entry {
        id: "quiet_while_sharing",
        kind: Kind::Choice(&["normal", "quiet", "hideFromShare", "hide"]),
        section: "notch",
        about: "What Nook does while the screen is shared: nothing changes, quiet (no pop-ups), quiet and left out of the share, or hidden.",
        highlight: Some("When you share your screen"),
    },
    Entry {
        id: "quiet_in_meetings",
        kind: Kind::Choice(&["normal", "quiet", "hide"]),
        section: "notch",
        about: "What Nook does during a meeting or call: nothing changes, quiet (no pop-ups), or hidden.",
        highlight: Some("During a meeting"),
    },
    Entry {
        id: "quiet_use_calendar",
        kind: Kind::Toggle,
        section: "notch",
        about: "An event going on in the calendar counts as a meeting, not only a call.",
        highlight: Some("Count events in your calendar"),
    },
    Entry {
        id: "hide_from_captures",
        kind: Kind::Toggle,
        section: "notch",
        about: "Always leave Nook out of screen sharing, screenshots and recordings.",
        highlight: Some("Always keep Nook out of screen sharing"),
    },
    Entry {
        id: "show_in_screenshots",
        kind: Kind::Toggle,
        section: "notch",
        about: "System screenshots do not count as sharing, so Nook appears in them.",
        highlight: Some("Show Nook in your screenshots"),
    },
    Entry {
        id: "quiet_while_watching",
        kind: Kind::Toggle,
        section: "notifications",
        about: "No notices about the agent session or chat the user is looking at; its requests stay in its own window.",
        highlight: Some("Quiet while you're watching"),
    },
    // Assistant, Brain, Connections
    Entry {
        id: "selection_ask",
        kind: Kind::Toggle,
        section: "assistant",
        about: "A bar above words selected in Nook asks about them.",
        highlight: Some("Ask about selected text"),
    },
    Entry {
        id: "suggest_chat_actions",
        kind: Kind::Toggle,
        section: "autocomplete",
        about: "Nook reads the newest messages of an open conversation and offers what it can do for them above the field.",
        highlight: Some("Suggest actions from conversations"),
    },
    Entry {
        id: "evidence_first",
        kind: Kind::Toggle,
        section: "brain",
        about: "Local quality: copy the evidence out of each document first and answer from those quotes (slower, more accurate).",
        highlight: Some("Evidence first"),
    },
    Entry {
        id: "check_answers",
        kind: Kind::Toggle,
        section: "brain",
        about: "Local quality: check numbers, times, addresses and links in an answer against its sources.",
        highlight: Some("Check answers"),
    },
    Entry {
        id: "music_history",
        kind: Kind::Toggle,
        section: "connections",
        about: "Keep what the user listens to on this computer, for Recent tracks and Music statistics.",
        highlight: Some("Keep listening history"),
    },
    // Autocomplete and dictation
    Entry {
        id: "autocomplete",
        kind: Kind::Toggle,
        section: "autocomplete",
        about: "Suggest the next words while typing in any app (on this computer).",
        highlight: Some("Complete sentences as you type"),
    },
    Entry {
        id: "autocomplete_max_words",
        kind: Kind::Choice(MAX_WORDS),
        section: "autocomplete",
        about: "The most words one suggestion holds.",
        highlight: Some("Suggestions"),
    },
    Entry {
        id: "autocomplete_mid_line",
        kind: Kind::Toggle,
        section: "autocomplete",
        about: "Also suggest while editing a sentence, with words after the cursor.",
        highlight: Some("In the middle of a line"),
    },
    Entry {
        id: "autocomplete_menu_bar_count",
        kind: Kind::Toggle,
        section: "autocomplete",
        about: "Show today's completed word count in the tray tooltip.",
        highlight: Some("Words today in the tray tooltip"),
    },
    Entry {
        id: "composer_suggestions",
        kind: Kind::Toggle,
        section: "autocomplete",
        about: "Suggestions while writing to an agent or to Nook, also with autocomplete off elsewhere.",
        highlight: Some("Suggest how your message goes on"),
    },
    Entry {
        id: "autocomplete_learn",
        kind: Kind::Toggle,
        section: "autocompleteStyle",
        about: "Learn the user's way of writing from what they type (kept encrypted on this computer).",
        highlight: Some("Learn from what you write"),
    },
    Entry {
        id: "autocomplete_emoji",
        kind: Kind::Toggle,
        section: "autocompleteStyle",
        about: "Offer emoji for the word just typed (with a colon).",
        highlight: Some("Emoji with a colon"),
    },
    Entry {
        id: "dictation_cleanup",
        kind: Kind::Toggle,
        section: "dictation",
        about: "Clean dictated words up with Nook's brain before pasting them.",
        highlight: Some("Tidy up by Nook"),
    },
    Entry {
        id: "dictation_prompt_mode",
        kind: Kind::Toggle,
        section: "dictation",
        about: "What the user says becomes a structured prompt for an agent (goal, context, steps, done when).",
        highlight: Some("Prompt mode"),
    },
    Entry {
        id: "dictation_history",
        kind: Kind::Toggle,
        section: "dictation",
        about: "Keep a history of what was dictated, to paste again and for Nook to search.",
        highlight: Some("Keep history"),
    },
    // Coding agents and sessions
    Entry {
        id: "default_agent",
        kind: Kind::Choice(AGENTS),
        section: "sessions",
        about: "The coding agent a new session starts with.",
        highlight: Some("Default agent"),
    },
    Entry {
        id: "default_mode",
        kind: Kind::Choice(&["agent", "plan"]),
        section: "sessions",
        about: "A new session starts working (agent) or first makes a plan (plan).",
        highlight: Some("Default mode"),
    },
    Entry {
        id: "default_isolation",
        kind: Kind::Choice(&["folder", "worktree"]),
        section: "sessions",
        about: "A new session works in the project folder itself or in its own git worktree.",
        highlight: Some("Default isolation"),
    },
    Entry {
        id: "online_model_list",
        kind: Kind::Toggle,
        section: "sessions",
        about: "Fetch a fresh list of agent models from Nook's repository; off uses the list that came with the app.",
        highlight: Some("Model per agent"),
    },
    Entry {
        id: "steer_by_default",
        kind: Kind::Toggle,
        section: "sessions",
        about: "A message typed while an agent works steers the turn (Ctrl+Enter queues); off: it waits in line.",
        highlight: Some("A message during a turn steers the agent (Ctrl+Enter queues it)"),
    },
    Entry {
        id: "max_working_sessions",
        kind: Kind::Choice(&["0", "2", "3", "4", "6", "8"]),
        section: "sessions",
        about: "At most this many sessions work at once; a turn past it waits. 0: no limit.",
        highlight: Some("Behavior"),
    },
    Entry {
        id: "timeline_detail",
        kind: Kind::Choice(&["everything", "hideSucceeded", "noTools", "zen"]),
        section: "sessions",
        about: "How much of an agent's work a session's timeline shows: everything, without succeeded tools, without tools, or only the conversation (zen).",
        highlight: Some("Agent's work in the timeline"),
    },
    Entry {
        id: "screen_reader_announcements",
        kind: Kind::Choice(&["off", "replies", "everything"]),
        section: "sessions",
        about: "What a screen reader hears from the session on screen.",
        highlight: Some("Screen reader announcements"),
    },
    Entry {
        id: "auto_titles",
        kind: Kind::Toggle,
        section: "sessions",
        about: "A new session gets a short title written by a small model.",
        highlight: Some("Write session titles automatically (small model)"),
    },
    Entry {
        id: "suggest_next_prompt",
        kind: Kind::Toggle,
        section: "sessions",
        about: "After an agent's turn the empty composer shows the message the user will likely send next.",
        highlight: Some("Behavior"),
    },
    Entry {
        id: "auto_archive_days",
        kind: Kind::Choice(&["0", "7", "30", "90"]),
        section: "sessions",
        about: "Sessions unused for this many days are archived by themselves. 0: never.",
        highlight: Some("Archive automatically after"),
    },
    Entry {
        id: "opencode_server",
        kind: Kind::Toggle,
        section: "agents",
        about: "Run OpenCode over its own server (questions, deny with a reason, effort); off: over ACP.",
        highlight: Some("OpenCode via its own server (questions, deny with a reason, effort)"),
    },
    Entry {
        id: "show_cost",
        kind: Kind::Toggle,
        section: "usage",
        about: "Show the costs agents report themselves.",
        highlight: Some("Show costs reported by agents"),
    },
    Entry {
        id: "idle_compaction",
        kind: Kind::Toggle,
        section: "usage",
        about: "Summarize a long idle session shortly before its prompt cache expires, so the next message costs less.",
        highlight: None,
    },
    Entry {
        id: "auto_compact_tokens",
        kind: Kind::Choice(&["0", "150000", "250000", "350000", "500000"]),
        section: "usage",
        about: "Summarize (/compact) a session whose context grows past this many tokens when its turn ends. 0: off.",
        highlight: None,
    },
    Entry {
        id: "provider_traffic_log",
        kind: Kind::Toggle,
        section: "maintenance",
        about: "Keep what agents and Nook say to each other, per session, for diagnosing problems.",
        highlight: Some("Keep agent traffic"),
    },
    // Projects, worktrees and pull requests
    Entry {
        id: "branch_prefix",
        kind: Kind::Text(BRANCH_PREFIX_PATTERN),
        section: "worktrees",
        about: "Prefix of the branches Nook creates (nook gives nook/fix-login-3fa2); empty for the default.",
        highlight: Some("Branch prefix"),
    },
    Entry {
        id: "fast_worktrees",
        kind: Kind::Toggle,
        section: "worktrees",
        about: "Clone new worktrees from a cached checkout when supported by the filesystem.",
        highlight: Some("New worktrees"),
    },
    Entry {
        id: "worktree_submodules",
        kind: Kind::Choice(&["recursive", "topLevel", "skip"]),
        section: "worktrees",
        about: "How new worktrees check out submodules, unless a project sets its own.",
        highlight: Some("New worktrees"),
    },
    Entry {
        id: "auto_pull_default_branch",
        kind: Kind::Toggle,
        section: "worktrees",
        about: "Fast-forward each project's default branch in its main checkout when it is clean.",
        highlight: Some("New worktrees"),
    },
    Entry {
        id: "clone_host_layout",
        kind: Kind::Toggle,
        section: "worktrees",
        about: "Clones go into <host>/<owner>/<repo> under the folder cloned into.",
        highlight: Some("New worktrees"),
    },
    Entry {
        id: "worktree_cleanup_on_merge",
        kind: Kind::Toggle,
        section: "worktrees",
        about: "Remove a session's worktree once its pull request is merged (never one in use or with uncommitted changes).",
        highlight: Some("Worktree cleanup"),
    },
    Entry {
        id: "worktree_cleanup_days",
        kind: Kind::Choice(WORKTREE_CLEANUP_DAYS),
        section: "worktrees",
        about: "Remove a worktree this many days after its session settled. 0: never.",
        highlight: Some("Worktree cleanup"),
    },
    Entry {
        id: "worktree_cleanup_inactive_days",
        kind: Kind::Choice(WORKTREE_CLEANUP_DAYS),
        section: "worktrees",
        about: "Remove a worktree nobody touched for this many days. 0: never.",
        highlight: Some("Worktree cleanup"),
    },
    Entry {
        id: "worktree_cleanup_unchanged",
        kind: Kind::Toggle,
        section: "worktrees",
        about: "Remove a worktree whose session changed nothing.",
        highlight: Some("Worktree cleanup"),
    },
    Entry {
        id: "worktree_cleanup_on_delete",
        kind: Kind::Toggle,
        section: "worktrees",
        about: "Remove a session's worktree when the session is deleted.",
        highlight: Some("Worktree cleanup"),
    },
    Entry {
        id: "worktree_keep_when",
        kind: Kind::Choice(&["uncommittedChanges", "anyLocalFiles", "editedTrackedFiles"]),
        section: "worktrees",
        about: "Which local changes keep a worktree from being removed.",
        highlight: Some("Worktree cleanup"),
    },
    Entry {
        id: "commit_style",
        kind: Kind::Choice(&["standard", "conventional", "repository", "custom"]),
        section: "pullRequests",
        about: "How commit messages and pull requests are written: standard, Conventional Commits, the repository's own style, or the user's instructions.",
        highlight: Some("Commit style"),
    },
    Entry {
        id: "no_agent_credits",
        kind: Kind::Toggle,
        section: "pullRequests",
        about: "Tell coding agents never to add AI co-author trailers or attribution lines in commits.",
        highlight: Some("No agent credits in commits"),
    },
    Entry {
        id: "strip_agent_credits",
        kind: Kind::Toggle,
        section: "pullRequests",
        about: "Strip AI agent credits from commit or pull request text Nook writes or merges.",
        highlight: Some("Strip agent credits on commit or merge"),
    },
    Entry {
        id: "browser_sign_in",
        kind: Kind::Choice(&["ask", "keep", "forget"]),
        section: "openIn",
        about: "What browsers do with sign-ins in projects that do not set their own, and in Nook's own browser.",
        highlight: Some("Browser sign-ins"),
    },
];

/// Settings anyone may read but only the user changes, by hand in Settings: they let Nook or agents do more without
/// asking, or send more out of the computer.
pub const LOCKED: &[Locked] = &[
    Locked {
        id: "brain",
        section: "brain",
        about: "The AI Nook thinks with: on this computer or a provider, and its model.",
        highlight: Some("Where Nook thinks"),
    },
    Locked {
        id: "nook_access",
        section: "assistant",
        about: "What Nook may do without asking: ask for everything, small things right away, or more by itself.",
        highlight: Some("What Nook may do"),
    },
    Locked {
        id: "privacy_level",
        section: "privacy",
        about: "How tightly Nook guards what an external brain sees: open, balanced or strict.",
        highlight: None,
    },
    Locked {
        id: "kept_on_this_mac",
        section: "privacy",
        about: "Sources only a brain on this computer may read; agents never get them.",
        highlight: None,
    },
    Locked {
        id: "never_read_apps",
        section: "permissions",
        about: "Apps Nook never reads, on top of the password managers.",
        highlight: None,
    },
    Locked {
        id: "default_permission",
        section: "sessions",
        about: "What a new agent session may do without asking: ask, accept edits or bypass.",
        highlight: Some("Default permissions"),
    },
    Locked {
        id: "agent_tools",
        section: "automation",
        about: "Whether coding agents may use Nook's terminal, browser, pull requests and other bridge tools.",
        highlight: Some("Agents may use Nook's terminal, browser and pull requests"),
    },
    Locked {
        id: "scheduled_tasks",
        section: "automation",
        about: "Whether scheduled tasks (interval, fixed time, webhook) may start sessions by themselves.",
        highlight: Some("Allow scheduled tasks"),
    },
    Locked {
        id: "public_webhooks",
        section: "automation",
        about: "Whether webhooks reach this computer from the internet through the relay.",
        highlight: Some("Port for webhooks (0 = off)"),
    },
    Locked {
        id: "worktree_root",
        section: "worktrees",
        about: "The folder new worktrees are created in.",
        highlight: Some("Worktree folder"),
    },
    Locked {
        id: "agent_instructions",
        section: "sessions",
        about: "Instructions every agent gets in every project, unless a project sets its own.",
        highlight: Some("Instructions for every agent"),
    },
    Locked {
        id: "commit_instructions",
        section: "pullRequests",
        about: "The user's own instructions for commit messages and pull requests (commit_style custom).",
        highlight: Some("Commit style"),
    },
    Locked {
        id: "title_instructions",
        section: "sessions",
        about: "The user's own rules for written session titles.",
        highlight: Some("Your own rules for titles"),
    },
    Locked {
        id: "auto_resume_limited",
        section: "sessions",
        about: "A session stopped by a usage limit goes on by itself, without a click, once the limit resets.",
        highlight: Some("Resume automatically once a usage limit resets"),
    },
    Locked {
        id: "continue_after_relaunch",
        section: "sessions",
        about: "A session that quitting or restarting Nook cut off goes on by itself, without a click, at the next launch.",
        highlight: Some("When a session stops or Nook restarts"),
    },
    Locked {
        id: "trusted_project_commands",
        section: "projects",
        about: "nook.json commands the user allowed to run by themselves (worktree setup, runOnSettle), per project.",
        highlight: None,
    },
];

/// Every Settings subject with its sidebar host page, English name and English subtitle (mirroring
/// `src/lib/settings-pages.ts` and `src/views/settings/intro.ts`).
pub const PAGES: &[PageInfo] = &[
    PageInfo { id: "start", host: "start", title: "Overview", subtitle: "What works, and what still needs you" },
    PageInfo { id: "general", host: "general", title: "General", subtitle: "Languages, the session list and confirmations" },
    PageInfo { id: "notch", host: "general", title: "Bar & windows", subtitle: "Where Nook shows, and how it behaves in meetings" },
    PageInfo { id: "appearance", host: "appearance", title: "Appearance", subtitle: "How Nook looks, and Nook as a buddy" },
    PageInfo { id: "notifications", host: "notifications", title: "Notifications", subtitle: "How notices show, and who may send them" },
    PageInfo {
        id: "notificationApps",
        host: "notifications",
        title: "Notifications per app",
        subtitle: "Which apps, agents and chats may notify you",
    },
    PageInfo {
        id: "sound",
        host: "notifications",
        title: "Sound & voice",
        subtitle: "Sounds, reading aloud, \u{201c}Hey Nook\u{201d} and speech recognition",
    },
    PageInfo { id: "shortcuts", host: "shortcuts", title: "Shortcuts", subtitle: "Keys that work anywhere and in the panel" },
    PageInfo { id: "games", host: "games", title: "Gamer Mode", subtitle: "Nook keeps quiet while you play" },
    PageInfo { id: "brain", host: "brain", title: "Brain", subtitle: "Which AI Nook thinks with" },
    PageInfo { id: "assistant", host: "assistant", title: "Assistant", subtitle: "What Nook sees and does by itself" },
    PageInfo { id: "memory", host: "assistant", title: "Memory", subtitle: "What Nook remembers about you" },
    PageInfo {
        id: "instructions",
        host: "assistant",
        title: "Instructions",
        subtitle: "Answer style, saved prompts, spaces and what the model reads",
    },
    PageInfo { id: "autocomplete", host: "autocomplete", title: "Autocomplete", subtitle: "Complete sentences as you type, in any app" },
    PageInfo {
        id: "autocompleteApps",
        host: "autocomplete",
        title: "Apps and sites",
        subtitle: "Where completing is on or off, and per-app settings",
    },
    PageInfo {
        id: "autocompleteStyle",
        host: "autocomplete",
        title: "Style and context",
        subtitle: "What the model reads, your own words and extras",
    },
    PageInfo {
        id: "autocompletePlayground",
        host: "autocomplete",
        title: "Playground",
        subtitle: "Try completing without leaving Settings",
    },
    PageInfo { id: "autocompleteStats", host: "autocomplete", title: "Statistics", subtitle: "What completing saved you" },
    PageInfo { id: "dictation", host: "autocomplete", title: "Dictation", subtitle: "Talk instead of typing, in any app" },
    PageInfo { id: "agents", host: "agents", title: "Coding agents", subtitle: "Linking your agents and their accounts" },
    PageInfo { id: "skills", host: "agents", title: "Skills", subtitle: "The skills your agents read, for yourself and per project" },
    PageInfo { id: "usage", host: "agents", title: "Usage & costs", subtitle: "What your agents used, and their limits" },
    PageInfo { id: "sessions", host: "sessions", title: "Sessions", subtitle: "What a new session starts with, and how sessions behave" },
    PageInfo { id: "worktrees", host: "sessions", title: "Worktrees", subtitle: "Where new worktrees go and when Nook cleans them up" },
    PageInfo { id: "openIn", host: "sessions", title: "Editor & browser", subtitle: "Where a session's files and links open" },
    PageInfo { id: "archive", host: "sessions", title: "Archive", subtitle: "Archived sessions and conversations" },
    PageInfo { id: "automation", host: "automation", title: "Automation", subtitle: "Scheduled tasks, and what agents may use of Nook" },
    PageInfo { id: "projects", host: "projects", title: "Projects", subtitle: "What one project sets for itself" },
    PageInfo {
        id: "pullRequests",
        host: "projects",
        title: "Pull requests",
        subtitle: "The repositories Nook watches, and how pull requests are watched",
    },
    PageInfo { id: "chats", host: "chats", title: "Chat apps", subtitle: "WhatsApp, Telegram, Slack and the rest, and how chats are read" },
    PageInfo {
        id: "connections",
        host: "connections",
        title: "Services",
        subtitle: "Online services, your own servers and the apps on this computer",
    },
    PageInfo { id: "iphone", host: "iphone", title: "Companion", subtitle: "Nook on your iPhone, also away from home" },
    PageInfo { id: "machines", host: "iphone", title: "Machines", subtitle: "Computers your agents work on over SSH" },
    PageInfo { id: "privacy", host: "privacy", title: "Privacy level", subtitle: "What a cloud AI may see, and forgetting what Nook saw" },
    PageInfo {
        id: "permissions",
        host: "privacy",
        title: "Access",
        subtitle: "The computer's permissions and the accounts Nook can reach",
    },
    PageInfo { id: "activityLog", host: "privacy", title: "Activity log", subtitle: "What Nook did, and when" },
    PageInfo { id: "maintenance", host: "maintenance", title: "Maintenance", subtitle: "Updates, background activity and diagnostics" },
    PageInfo { id: "about", host: "maintenance", title: "About Nook", subtitle: "Version, source code and license" },
];

pub fn ids() -> Vec<&'static str> {
    ENTRIES.iter().map(|e| e.id).collect()
}

pub fn entry(id: &str) -> Option<&'static Entry> {
    let key = id.trim().to_lowercase();
    let canonical = match key.as_str() {
        "notch_placement" => "bar_placement",
        "show_notch" => "show_bar",
        "notch_on_all_screens" => "bar_on_all_screens",
        "appearance_mode" => "theme",
        "browser_sign_in_policy" => "browser_sign_in",
        other => other,
    };
    ENTRIES.iter().find(|e| e.id == canonical)
}

pub fn locked_entry(id: &str) -> Option<&'static Locked> {
    let key = id.trim().to_lowercase();
    let canonical = match key.as_str() {
        "kept_on_this_device" => "kept_on_this_mac",
        other => other,
    };
    LOCKED.iter().find(|item| item.id == canonical)
}

pub fn page_info(id: &str) -> Option<&'static PageInfo> {
    PAGES.iter().find(|p| p.id == id)
}

/// Which backing store persists a changeable setting.
pub fn storage(id: &str) -> Storage {
    match id {
        "dictation" | "dictation_cleanup" | "dictation_prompt_mode" | "dictation_history" => Storage::Flow,
        "online_lyrics" | "music_history" => Storage::ServicePrefs,
        "auto_titles" => Storage::Automation,
        "default_agent"
        | "default_mode"
        | "default_isolation"
        | "online_model_list"
        | "steer_by_default"
        | "max_working_sessions"
        | "timeline_detail"
        | "screen_reader_announcements"
        | "suggest_next_prompt"
        | "auto_archive_days"
        | "opencode_server"
        | "show_cost"
        | "idle_compaction"
        | "auto_compact_tokens"
        | "provider_traffic_log"
        | "branch_prefix"
        | "commit_style"
        | "no_agent_credits"
        | "strip_agent_credits"
        | "browser_sign_in" => Storage::Workspace,
        _ => Storage::Settings,
    }
}

/// Where `open_settings` goes: the page of the setting it names (with its highlight title when known), else the
/// requested section (defaulting to `"start"`).
pub fn target(section: &str, setting: &str) -> (&'static str, Option<&'static str>) {
    if !setting.trim().is_empty() {
        if let Some(e) = entry(setting) {
            return (e.section, e.highlight);
        }
        if let Some(item) = locked_entry(setting) {
            return (item.section, item.highlight);
        }
    }
    if let Some(&sec) = SECTIONS.iter().find(|&&s| s == section.trim()) {
        return (sec, None);
    }
    ("start", None)
}

/// The options in words for the model: "on/off", "a/b/c", or what the text looks like.
pub fn options(entry: &Entry) -> String {
    match entry.kind {
        Kind::Toggle => "on/off".to_string(),
        Kind::Choice(values) => values.join("/"),
        Kind::Text(pattern) => format!("text matching {pattern}"),
    }
}

pub fn query_words(query: &str) -> Vec<String> {
    query
        .to_lowercase()
        .split(|c: char| c == ' ' || c == '_' || c == ',' || c.is_whitespace())
        .filter(|w| !w.is_empty())
        .map(String::from)
        .collect()
}

/// The changeable settings a question is about: every word of it in the id, the description or the section. Empty: all.
pub fn matching(query: &str) -> Vec<&'static Entry> {
    let words = query_words(query);
    if words.is_empty() {
        return ENTRIES.iter().collect();
    }
    ENTRIES
        .iter()
        .filter(|e| {
            let haystack = format!("{} {} {}", e.id.replace('_', " "), e.about, e.section).to_lowercase();
            words.iter().all(|w| haystack.contains(w))
        })
        .collect()
}

/// The read-only settings a question is about, matched as [`matching`] does.
pub fn matching_locked(query: &str) -> Vec<&'static Locked> {
    let words = query_words(query);
    if words.is_empty() {
        return LOCKED.iter().collect();
    }
    LOCKED
        .iter()
        .filter(|item| {
            let haystack = format!("{} {} {}", item.id.replace('_', " "), item.about, item.section).to_lowercase();
            words.iter().all(|w| haystack.contains(w))
        })
        .collect()
}

const ON_WORDS: &[&str] = &["on", "true", "yes", "1", "enable", "enabled", "aan", "ja", "an", "ein", "oui", "activé", "sí", "si"];
const OFF_WORDS: &[&str] = &["off", "false", "no", "0", "disable", "disabled", "uit", "nee", "aus", "nein", "non", "désactivé", "apagado"];
/// "Nothing" for a number (never, no limit) or a text (empty).
const NONE_WORDS: &[&str] =
    &["none", "never", "empty", "nooit", "geen", "leeg", "nie", "keine", "jamais", "aucun", "nunca", "ninguno", "\"\""];

/// Language names in the five languages, the placements, the looks, the face styles, the energy modes and notice styles.
const ALIASES: &[(&str, &str)] = &[
    ("english", "en"),
    ("engels", "en"),
    ("englisch", "en"),
    ("anglais", "en"),
    ("inglés", "en"),
    ("ingles", "en"),
    ("dutch", "nl"),
    ("nederlands", "nl"),
    ("niederländisch", "nl"),
    ("néerlandais", "nl"),
    ("neerlandés", "nl"),
    ("german", "de"),
    ("duits", "de"),
    ("deutsch", "de"),
    ("allemand", "de"),
    ("alemán", "de"),
    ("aleman", "de"),
    ("french", "fr"),
    ("frans", "fr"),
    ("französisch", "fr"),
    ("français", "fr"),
    ("francais", "fr"),
    ("francés", "fr"),
    ("spanish", "es"),
    ("spaans", "es"),
    ("spanisch", "es"),
    ("espagnol", "es"),
    ("español", "es"),
    ("espanol", "es"),
    ("floating", "floating"),
    ("zwevend", "floating"),
    ("schwebend", "floating"),
    ("flottant", "floating"),
    ("flotante", "floating"),
    ("notch", "top"),
    ("in the notch", "top"),
    ("in de notch", "top"),
    ("in der notch", "top"),
    ("bar", "top"),
    ("at the top", "top"),
    ("bovenaan", "top"),
    ("oben", "top"),
    ("en haut", "top"),
    ("arriba", "top"),
    ("minimaal", "minimal"),
    ("minimaliste", "minimal"),
    ("minimalista", "minimal"),
    ("minimalistisch", "minimal"),
    ("klassiek", "classic"),
    ("klassisch", "classic"),
    ("classique", "classic"),
    ("clásico", "classic"),
    ("clasico", "classic"),
    ("speels", "playful"),
    ("verspielt", "playful"),
    ("ludique", "playful"),
    ("divertido", "playful"),
    ("fun", "playful"),
    ("licht", "light"),
    ("hell", "light"),
    ("clair", "light"),
    ("claro", "light"),
    ("donker", "dark"),
    ("dunkel", "dark"),
    ("sombre", "dark"),
    ("oscuro", "dark"),
    ("systeem", "system"),
    ("auto", "automatic"),
    ("automatisch", "automatic"),
    ("automatique", "automatic"),
    ("automático", "automatic"),
    ("automatico", "automatic"),
    ("zuinig", "saver"),
    ("spaarstand", "saver"),
    ("battery saver", "saver"),
    ("sparsam", "saver"),
    ("économe", "saver"),
    ("econome", "saver"),
    ("ahorro", "saver"),
    ("eco", "saver"),
    ("full power", "full"),
    ("volle kracht", "full"),
    ("volle kraft", "full"),
    ("pleine puissance", "full"),
    ("máxima potencia", "full"),
    ("maxima potencia", "full"),
    ("performance", "full"),
    ("detailed", "card"),
    ("kaart", "card"),
    ("compact", "strip"),
    ("line", "strip"),
    ("one line", "strip"),
    ("regel", "strip"),
    ("één regel", "strip"),
    ("een regel", "strip"),
    ("notification", "system"),
    ("melding", "system"),
    ("systeemmelding", "system"),
    ("list", "off"),
    ("only in the list", "off"),
    ("alleen in de lijst", "off"),
    ("uit", "off"),
    ("on", "keep"),
    ("off", "forget"),
];

/// The value a setting takes for what was asked: "on"/"off" for a switch, one of the options for a choice (preserving
/// canonical case like `"redGreen"`), or a text matching its pattern. `None` when it does not fit.
pub fn value(raw: &str, entry: &Entry) -> Option<String> {
    let trimmed = raw.trim();
    let text = trimmed.to_lowercase();
    match entry.kind {
        Kind::Toggle if ON_WORDS.contains(&text.as_str()) => Some("on".into()),
        Kind::Toggle if OFF_WORDS.contains(&text.as_str()) => Some("off".into()),
        Kind::Toggle => None,
        Kind::Choice(options) => {
            // Options keep their own case ("redGreen", "hideSucceeded"); what was asked may not.
            if let Some(&option) = options.iter().find(|o| o.to_lowercase() == text) {
                return Some(option.to_string());
            }
            // "never", "off" or "none" for a number of days, sessions or tokens is its 0.
            if options.contains(&"0") && (OFF_WORDS.contains(&text.as_str()) || NONE_WORDS.contains(&text.as_str())) {
                return Some("0".into());
            }
            // "auto" is the answer language's own option, and an energy mode elsewhere.
            ALIASES.iter().filter(|(word, _)| *word == text).map(|(_, to)| *to).find(|to| options.contains(to)).map(str::to_string)
        }
        Kind::Text(pattern) => {
            let val = if NONE_WORDS.contains(&text.as_str()) { "" } else { trimmed };
            let re = Regex::new(pattern).ok()?;
            re.is_match(val).then(|| val.to_string())
        }
    }
}

fn flag(on: bool) -> String {
    if on { "on" } else { "off" }.into()
}

fn energy_id(mode: EnergyMode) -> &'static str {
    match mode {
        EnergyMode::Automatic => "automatic",
        EnergyMode::Saver => "saver",
        EnergyMode::Full => "full",
    }
}

fn quiet_id(b: QuietBehavior) -> &'static str {
    match b {
        QuietBehavior::Normal => "normal",
        QuietBehavior::Quiet => "quiet",
        QuietBehavior::HideFromShare => "hideFromShare",
        QuietBehavior::Hide => "hide",
    }
}

fn parse_quiet(value: &str) -> Option<QuietBehavior> {
    match value {
        "normal" => Some(QuietBehavior::Normal),
        "quiet" => Some(QuietBehavior::Quiet),
        "hideFromShare" => Some(QuietBehavior::HideFromShare),
        "hide" => Some(QuietBehavior::Hide),
        _ => None,
    }
}

fn agent_notice_value(style: NoticeStyle) -> &'static str {
    match style {
        NoticeStyle::Card => "detailed",
        NoticeStyle::Strip => "compact",
        NoticeStyle::System => "system",
        NoticeStyle::Off => "off",
    }
}

fn mode_id(mode: ExecutionMode) -> &'static str {
    match mode {
        ExecutionMode::Agent => "agent",
        ExecutionMode::Plan => "plan",
    }
}

fn isolation_id(isolation: IsolationMode) -> &'static str {
    match isolation {
        IsolationMode::Folder => "folder",
        IsolationMode::Worktree => "worktree",
    }
}

fn permission_id(policy: PermissionPolicy) -> &'static str {
    match policy {
        PermissionPolicy::Ask => "ask",
        PermissionPolicy::AcceptEdits => "acceptEdits",
        PermissionPolicy::Bypass => "bypass",
    }
}

fn commit_style_id(style: CommitStyle) -> &'static str {
    match style {
        CommitStyle::Standard => "standard",
        CommitStyle::Conventional => "conventional",
        CommitStyle::Repository => "repository",
        CommitStyle::Custom => "custom",
    }
}

fn privacy_level_id(level: crate::brain::privacy_level::PrivacyLevel) -> &'static str {
    match level {
        crate::brain::privacy_level::PrivacyLevel::Open => "open",
        crate::brain::privacy_level::PrivacyLevel::Balanced => "balanced",
        crate::brain::privacy_level::PrivacyLevel::Strict => "strict",
    }
}

fn parse_provider(id: &str) -> Option<RunProvider> {
    RunProvider::ALL.into_iter().find(|p| p.id() == id)
}

/// The current value of a setting across all backing stores, as [`value`] writes it.
pub fn current_in(state: &CatalogState, id: &str) -> String {
    let settings = &state.settings;
    let ws = &state.workspace;
    match id {
        "app_language" => settings.app_language.clone(),
        "answer_language" => settings.language.clone(),
        "nook_style" => settings.nook_look.preset_id().into(),
        "theme" => settings.theme.clone(),
        "bar_placement" => if settings.placement == "floating" { "floating" } else { "top" }.into(),
        "show_bar" => flag(settings.show_bar),
        "bar_on_all_screens" => flag(settings.bar_on_all_screens),
        "hide_when_idle" => flag(settings.hide_when_idle),
        "open_on_hover" => flag(settings.open_on_hover),
        "open_window_at_launch" => flag(settings.open_window_at_launch),
        "energy_mode" => energy_id(settings.energy_mode).into(),
        "web_search" => flag(settings.web_search),
        "think_along" => flag(settings.auto_watch),
        "track_screens" => flag(settings.live_screen),
        "screens_with_every_question" => flag(settings.screen_with_every_question),
        "speak_answers" => flag(settings.speak_answers),
        "wake_word" => flag(settings.wake_word),
        "dictation" => flag(state.flow.enabled),
        "agent_sounds" => flag(settings.sounds),
        "notices_agents" => {
            NoticeStyle::from_id(&settings.agent_notice).unwrap_or_else(|| settings.notice_rules.style(NoticeSource::Agents)).id().into()
        }
        "notices_chats" => settings.notice_rules.style(NoticeSource::Chats).id().into(),
        "notices_nook" => settings.notice_rules.style(NoticeSource::Nook).id().into(),
        "notices_suggestions" => settings.notice_rules.style(NoticeSource::Suggestions).id().into(),
        "use_memory" => flag(settings.use_memory),
        "learn_from_chats" => flag(settings.learn_from_chats),
        "online_lyrics" => flag(state.prefs.online_lyrics),
        // Appearance
        "density" => settings.density.clone(),
        "diff_colors" => settings.diff_colors.clone(),
        "render_math" => flag(settings.render_math),
        "rich_composer" => flag(settings.rich_composer),
        "buddy_moments" => flag(settings.buddy_moments),
        "buddy_tone" => settings.buddy_tone.clone(),
        "birthday" => settings.birthday.clone(),
        // Meetings and screen sharing
        "quiet_while_sharing" => quiet_id(settings.quiet_while_sharing).into(),
        "quiet_in_meetings" => quiet_id(settings.quiet_in_meetings.for_meeting()).into(),
        "quiet_use_calendar" => flag(settings.quiet_use_calendar),
        "hide_from_captures" => flag(settings.hide_from_captures),
        "show_in_screenshots" => flag(settings.show_in_screenshots),
        "quiet_while_watching" => flag(settings.notice_rules.quiet_while_watching),
        // Assistant, Brain, Connections
        "selection_ask" => flag(settings.selection_ask),
        "suggest_chat_actions" => flag(settings.suggest_chat_actions),
        "evidence_first" => flag(settings.evidence_first),
        "check_answers" => flag(settings.check_answers),
        "music_history" => flag(state.prefs.music_history),
        // Autocomplete and dictation
        "autocomplete" => flag(settings.autocomplete.enabled),
        "autocomplete_max_words" => settings.autocomplete.max_words.to_string(),
        "autocomplete_mid_line" => flag(settings.autocomplete.mid_line),
        "autocomplete_menu_bar_count" => flag(settings.autocomplete.menu_bar_count),
        "composer_suggestions" => flag(settings.autocomplete.composer_suggestions),
        "autocomplete_learn" => flag(settings.autocomplete.learn),
        "autocomplete_emoji" => flag(settings.autocomplete.emoji),
        "dictation_cleanup" => flag(state.flow.cleanup),
        "dictation_prompt_mode" => flag(state.flow.prompt_mode),
        "dictation_history" => flag(state.flow.keep_history),
        // Coding agents and sessions
        "default_agent" => ws.default_provider.id().into(),
        "default_mode" => mode_id(ws.default_mode).into(),
        "default_isolation" => isolation_id(ws.default_isolation).into(),
        "online_model_list" => flag(ws.online_model_list),
        "steer_by_default" => flag(ws.steer_by_default),
        "max_working_sessions" => ws.max_working_sessions.to_string(),
        "timeline_detail" => ws.timeline_detail.clone(),
        "screen_reader_announcements" => ws.screen_reader_announcements.clone(),
        "auto_titles" => flag(state.automation.auto_titles),
        "suggest_next_prompt" => flag(ws.suggest_next_prompt),
        "auto_archive_days" => ws.auto_archive_days.to_string(),
        "opencode_server" => flag(ws.open_code_server),
        "show_cost" => flag(ws.show_cost),
        "idle_compaction" => flag(ws.idle_compaction),
        "auto_compact_tokens" => ws.auto_compact_tokens.to_string(),
        "provider_traffic_log" => flag(ws.keep_traffic),
        // Projects, worktrees and pull requests
        "branch_prefix" => ws.branch_prefix.clone(),
        "fast_worktrees" => flag(settings.worktrees.fast_worktrees),
        "worktree_submodules" => settings.worktrees.submodules.clone(),
        "auto_pull_default_branch" => flag(settings.worktrees.auto_pull_default_branch),
        "clone_host_layout" => flag(settings.worktrees.clone_host_layout),
        "worktree_cleanup_on_merge" => flag(settings.worktrees.cleanup_on_merge),
        "worktree_cleanup_days" => settings.worktrees.cleanup_settled_days.to_string(),
        "worktree_cleanup_inactive_days" => settings.worktrees.cleanup_inactive_days.to_string(),
        "worktree_cleanup_unchanged" => flag(settings.worktrees.cleanup_unchanged),
        "worktree_cleanup_on_delete" => flag(settings.worktrees.cleanup_on_delete),
        "worktree_keep_when" => settings.worktrees.keep_when.clone(),
        "commit_style" => commit_style_id(ws.commit_style).into(),
        "no_agent_credits" => flag(ws.no_agent_credits),
        "strip_agent_credits" => flag(ws.strip_agent_credits),
        "browser_sign_in" => normalize_browser_sign_in_policy(&ws.browser_sign_in_policy).unwrap_or_else(|| "ask".into()),
        _ => String::new(),
    }
}

/// The value of a setting only the user changes, in words for the model; long texts are cut short.
pub fn locked_value(state: &CatalogState, id: &str) -> String {
    let settings = &state.settings;
    let ws = &state.workspace;
    let short_text = |value: &str| -> String {
        let clean = value.trim();
        if clean.is_empty() {
            return "(empty)".into();
        }
        let mut out: String = clean.chars().take(300).collect();
        if clean.chars().count() > 300 {
            out.push('…');
        }
        format!("\"{out}\"")
    };
    match id {
        "brain" => {
            let model = settings.active_model();
            let model_label = if model.is_empty() { "default" } else { model.as_str() };
            if settings.is_local_brain() {
                format!("on this computer ({}: {model_label})", settings.provider.id())
            } else {
                format!("{} ({model_label})", settings.provider.id())
            }
        }
        "nook_access" => settings.access().id().into(),
        "privacy_level" => privacy_level_id(settings.privacy_level).into(),
        "kept_on_this_mac" => {
            let mut kept: Vec<String> = settings.kept_here().iter().map(|s| sources::title(s)).collect();
            kept.sort();
            if kept.is_empty() {
                "(none)".into()
            } else {
                kept.join(", ")
            }
        }
        "never_read_apps" => {
            if settings.never_read_apps.is_empty() {
                "(none)".into()
            } else {
                settings.never_read_apps.join(", ")
            }
        }
        "default_permission" => permission_id(ws.default_permission).into(),
        "agent_tools" => flag(ws.agent_tools),
        "scheduled_tasks" => flag(state.automation.scheduled_tasks),
        "public_webhooks" => flag(state.automation.webhooks_public),
        "worktree_root" => {
            if ws.worktree_root.trim().is_empty() {
                "~/.nook/worktrees".into()
            } else {
                ws.worktree_root.clone()
            }
        }
        "agent_instructions" => short_text(&ws.agent_instructions),
        "commit_instructions" => short_text(&ws.commit_instructions),
        "title_instructions" => short_text(&state.automation.title_instructions),
        "auto_resume_limited" => flag(ws.auto_resume_limited),
        "continue_after_relaunch" => flag(ws.continue_after_relaunch),
        "trusted_project_commands" => {
            if state.trusted_projects.is_empty() {
                "(none)".into()
            } else {
                state.trusted_projects.iter().map(|(name, count)| format!("{name}: {count}")).collect::<Vec<_>>().join(", ")
            }
        }
        _ => String::new(),
    }
}

/// Writes a value [`value`] accepted for any catalog setting onto [`CatalogState`].
pub fn apply_in(state: &mut CatalogState, id: &str, value: &str) {
    let on = value == "on";
    let settings = &mut state.settings;
    let ws = &mut state.workspace;
    match id {
        "app_language" => settings.app_language = value.into(),
        "answer_language" => settings.language = value.into(),
        "nook_style" => {
            if let Some(look) = NookLook::preset(value) {
                settings.nook_look = look;
            }
        }
        "theme" => settings.theme = value.into(),
        "bar_placement" => settings.placement = value.into(),
        "show_bar" => settings.show_bar = on,
        "bar_on_all_screens" => settings.bar_on_all_screens = on,
        "hide_when_idle" => settings.hide_when_idle = on,
        "open_on_hover" => settings.open_on_hover = on,
        "open_window_at_launch" => settings.open_window_at_launch = on,
        "energy_mode" => {
            settings.energy_mode = match value {
                "saver" => EnergyMode::Saver,
                "full" => EnergyMode::Full,
                _ => EnergyMode::Automatic,
            }
        }
        "web_search" => settings.web_search = on,
        "think_along" => settings.auto_watch = on,
        "track_screens" => settings.live_screen = on,
        "screens_with_every_question" => settings.screen_with_every_question = on,
        "speak_answers" => settings.speak_answers = on,
        "wake_word" => settings.wake_word = on,
        "dictation" => state.flow.enabled = on,
        "agent_sounds" => settings.sounds = on,
        "notices_agents" => {
            if let Some(style) = NoticeStyle::from_id(value) {
                // Keep both fields in sync, just as `Voice.svelte` does when the user picks a style.
                settings.agent_notice = agent_notice_value(style).into();
                settings.notice_rules.set_style(NoticeSource::Agents, style);
            }
        }
        "notices_chats" => {
            if let Some(style) = NoticeStyle::from_id(value) {
                settings.notice_rules.set_style(NoticeSource::Chats, style);
            }
        }
        "notices_nook" => {
            if let Some(style) = NoticeStyle::from_id(value) {
                settings.notice_rules.set_style(NoticeSource::Nook, style);
            }
        }
        "notices_suggestions" => {
            if let Some(style) = NoticeStyle::from_id(value) {
                settings.notice_rules.set_style(NoticeSource::Suggestions, style);
            }
        }
        "use_memory" => settings.use_memory = on,
        "learn_from_chats" => settings.learn_from_chats = on,
        "online_lyrics" => state.prefs.online_lyrics = on,
        // Appearance
        "density" => settings.density = value.into(),
        "diff_colors" => settings.diff_colors = value.into(),
        "render_math" => settings.render_math = on,
        "rich_composer" => settings.rich_composer = on,
        "buddy_moments" => settings.buddy_moments = on,
        "buddy_tone" => settings.buddy_tone = value.into(),
        "birthday" => settings.birthday = value.into(),
        // Meetings and screen sharing
        "quiet_while_sharing" => {
            if let Some(q) = parse_quiet(value) {
                settings.quiet_while_sharing = q;
            }
        }
        "quiet_in_meetings" => {
            if let Some(q) = parse_quiet(value) {
                settings.quiet_in_meetings = q.for_meeting();
            }
        }
        "quiet_use_calendar" => settings.quiet_use_calendar = on,
        "hide_from_captures" => settings.hide_from_captures = on,
        "show_in_screenshots" => settings.show_in_screenshots = on,
        "quiet_while_watching" => settings.notice_rules.quiet_while_watching = on,
        // Assistant, Brain, Connections
        "selection_ask" => settings.selection_ask = on,
        "suggest_chat_actions" => settings.suggest_chat_actions = on,
        "evidence_first" => settings.evidence_first = on,
        "check_answers" => settings.check_answers = on,
        "music_history" => state.prefs.music_history = on,
        // Autocomplete and dictation
        "autocomplete" => settings.autocomplete.enabled = on,
        "autocomplete_max_words" => {
            if let Ok(n) = value.parse::<usize>() {
                settings.autocomplete.max_words = n.clamp(1, 20);
            }
        }
        "autocomplete_mid_line" => settings.autocomplete.mid_line = on,
        "autocomplete_menu_bar_count" => settings.autocomplete.menu_bar_count = on,
        "composer_suggestions" => settings.autocomplete.composer_suggestions = on,
        "autocomplete_learn" => settings.autocomplete.learn = on,
        "autocomplete_emoji" => settings.autocomplete.emoji = on,
        "dictation_cleanup" => state.flow.cleanup = on,
        "dictation_prompt_mode" => state.flow.prompt_mode = on,
        "dictation_history" => state.flow.keep_history = on,
        // Coding agents and sessions
        "default_agent" => {
            if let Some(provider) = parse_provider(value) {
                ws.default_provider = provider;
            }
        }
        "default_mode" => {
            ws.default_mode = match value {
                "plan" => ExecutionMode::Plan,
                _ => ExecutionMode::Agent,
            }
        }
        "default_isolation" => {
            ws.default_isolation = match value {
                "folder" => IsolationMode::Folder,
                _ => IsolationMode::Worktree,
            }
        }
        "online_model_list" => ws.online_model_list = on,
        "steer_by_default" => ws.steer_by_default = on,
        "max_working_sessions" => {
            if let Ok(n) = value.parse::<u32>() {
                ws.max_working_sessions = n;
            }
        }
        "timeline_detail" => ws.timeline_detail = value.into(),
        "screen_reader_announcements" => ws.screen_reader_announcements = value.into(),
        "auto_titles" => state.automation.auto_titles = on,
        "suggest_next_prompt" => ws.suggest_next_prompt = on,
        "auto_archive_days" => {
            if let Ok(n) = value.parse::<u32>() {
                ws.auto_archive_days = n;
            }
        }
        "opencode_server" => ws.open_code_server = on,
        "show_cost" => ws.show_cost = on,
        "idle_compaction" => ws.idle_compaction = on,
        "auto_compact_tokens" => {
            if let Ok(n) = value.parse::<u64>() {
                ws.auto_compact_tokens = n;
            }
        }
        "provider_traffic_log" => ws.keep_traffic = on,
        // Projects, worktrees and pull requests
        "branch_prefix" => ws.branch_prefix = normalized_branch_prefix(value),
        "fast_worktrees" => settings.worktrees.fast_worktrees = on,
        "worktree_submodules" => settings.worktrees.submodules = value.into(),
        "auto_pull_default_branch" => settings.worktrees.auto_pull_default_branch = on,
        "clone_host_layout" => settings.worktrees.clone_host_layout = on,
        "worktree_cleanup_on_merge" => settings.worktrees.cleanup_on_merge = on,
        "worktree_cleanup_days" => {
            if let Ok(n) = value.parse::<u32>() {
                settings.worktrees.cleanup_settled_days = n;
            }
        }
        "worktree_cleanup_inactive_days" => {
            if let Ok(n) = value.parse::<u32>() {
                settings.worktrees.cleanup_inactive_days = n;
            }
        }
        "worktree_cleanup_unchanged" => settings.worktrees.cleanup_unchanged = on,
        "worktree_cleanup_on_delete" => settings.worktrees.cleanup_on_delete = on,
        "worktree_keep_when" => settings.worktrees.keep_when = value.into(),
        "commit_style" => {
            ws.commit_style = match value {
                "conventional" => CommitStyle::Conventional,
                "repository" => CommitStyle::Repository,
                "custom" => CommitStyle::Custom,
                _ => CommitStyle::Standard,
            }
        }
        "no_agent_credits" => ws.no_agent_credits = on,
        "strip_agent_credits" => ws.strip_agent_credits = on,
        "browser_sign_in" => {
            if let Some(policy) = normalize_browser_sign_in_policy(value) {
                ws.browser_sign_in_policy = policy;
            }
        }
        _ => {}
    }
}

/// The current value of a [`Settings`]-backed setting, as [`value`] writes it.
pub fn current(settings: &Settings, id: &str) -> String {
    current_with(settings, Extras::default(), id)
}

/// The current value of a setting, including the two legacy `Services` fields (`dictation`, `online_lyrics`).
pub fn current_with(settings: &Settings, extras: Extras, id: &str) -> String {
    let mut state = CatalogState { settings: settings.clone(), ..Default::default() };
    state.flow.enabled = extras.dictation;
    state.prefs.online_lyrics = extras.online_lyrics;
    current_in(&state, id)
}

/// Writes a value [`value`] accepted for a [`Settings`]-backed setting.
pub fn apply(settings: &mut Settings, id: &str, value: &str) {
    let mut extras = Extras::default();
    apply_with(settings, &mut extras, id, value);
}

/// Writes a value [`value`] accepted for a [`Settings`] or [`Extras`] setting.
pub fn apply_with(settings: &mut Settings, extras: &mut Extras, id: &str, value: &str) {
    let mut state = CatalogState { settings: settings.clone(), ..Default::default() };
    state.flow.enabled = extras.dictation;
    state.prefs.online_lyrics = extras.online_lyrics;
    apply_in(&mut state, id, value);
    *settings = state.settings;
    extras.dictation = state.flow.enabled;
    extras.online_lyrics = state.prefs.online_lyrics;
}

/// What a Settings page holds, in English for the model: its name and subtitle as Settings shows them.
pub fn page_guide(page: &PageInfo) -> String {
    if page.subtitle.is_empty() {
        page.title.to_string()
    } else {
        format!("{}: {}", page.title, page.subtitle)
    }
}

fn host_page_title(host: &str) -> &str {
    match host {
        "autocomplete" => "Typing",
        "iphone" => "Devices",
        "privacy" => "Privacy",
        "maintenance" => "System",
        "projects" => "Projects & pull requests",
        other => page_info(other).map(|p| p.title).unwrap_or(other),
    }
}

fn place(section: &str) -> String {
    let label = page_info(section).map(|p| host_page_title(p.host)).unwrap_or(section);
    format!("Settings › {label}")
}

/// What `get_settings` returns: the settings the chat and agents may change (id, current value, options, what it does,
/// where), the ones only the user changes, and the Settings pages with what each holds. A `query` or a `section`
/// narrows all three down (a host page like `"sessions"` includes its sub-pages such as `"worktrees"` and `"openIn"`).
pub fn overview_filtered(state: &CatalogState, query: &str, section: Option<&str>) -> String {
    let in_section = |raw: &str| -> bool {
        let Some(filter) = section.filter(|s| !s.is_empty()) else { return true };
        raw == filter || page_info(raw).is_some_and(|p| p.host == filter)
    };
    let changeable: Vec<&Entry> = matching(query).into_iter().filter(|e| in_section(e.section)).collect();
    let locked: Vec<&Locked> = matching_locked(query).into_iter().filter(|item| in_section(item.section)).collect();
    let words = query_words(query);
    let pages: Vec<&PageInfo> = PAGES
        .iter()
        .filter(|page| {
            if !in_section(page.id) {
                return false;
            }
            if words.is_empty() {
                return true;
            }
            let haystack = format!("{} {}", page.id, page_guide(page)).to_lowercase();
            words.iter().all(|w| haystack.contains(w))
        })
        .collect();

    let mut lines: Vec<String> = Vec::new();
    if !changeable.is_empty() {
        lines.push("# Settings you can change with change_setting (the user approves each change)".into());
        for e in changeable {
            lines.push(format!("{} = {} [{}] — {} ({})", e.id, current_in(state, e.id), options(e), e.about, place(e.section)));
        }
    }
    if !locked.is_empty() {
        if !lines.is_empty() {
            lines.push(String::new());
        }
        lines.push("# Only the user changes these, by hand in Settings (open_settings with setting shows the place)".into());
        for item in locked {
            lines.push(format!("{} = {} — {} ({})", item.id, locked_value(state, item.id), item.about, place(item.section)));
        }
    }
    if !pages.is_empty() {
        if !lines.is_empty() {
            lines.push(String::new());
        }
        lines.push("# Settings pages (open_settings with section)".into());
        for page in pages {
            lines.push(format!("{}: {} ({})", page.id, page_guide(page), place(page.id)));
        }
    }
    if lines.is_empty() {
        return format!("No setting or Settings page matches \"{query}\". Call get_settings without query for all of them.");
    }
    lines.join("\n")
}

/// Every setting the chat may change, one per line: id, current value, options and what it does.
pub fn overview(settings: &Settings) -> String {
    overview_with(settings, Extras::default())
}

/// Every setting the chat may change, including the values from `Services`.
pub fn overview_with(settings: &Settings, extras: Extras) -> String {
    let mut state = CatalogState { settings: settings.clone(), ..Default::default() };
    state.flow.enabled = extras.dictation;
    state.prefs.online_lyrics = extras.online_lyrics;
    ENTRIES
        .iter()
        .map(|e| format!("{} = {} [{}] — {} (Settings › {})", e.id, current_in(&state, e.id), options(e), e.about, e.section))
        .collect::<Vec<_>>()
        .join("\n")
}

/// The result of a change, with the old value so it can be undone: "web_search: on (was off)".
pub fn result(id: &str, value: &str, old: &str) -> String {
    format!("{id}: {value} (was {old})")
}

/// The old value in a result made by `result`.
pub fn previous(result: &str) -> Option<String> {
    let start = result.find("(was ")? + 5;
    let end = result[start..].find(')')? + start;
    let old = result[start..end].trim();
    (!old.is_empty() && !old.contains(char::is_whitespace)).then(|| old.to_string())
}

/// The Settings subjects `open_settings` can show (`settingsSections` in `src/lib/settings-pages.ts`).
pub const SECTIONS: &[&str] = &[
    "start",
    "general",
    "notch",
    "appearance",
    "notifications",
    "notificationApps",
    "sound",
    "shortcuts",
    "games",
    "brain",
    "assistant",
    "memory",
    "instructions",
    "autocomplete",
    "autocompleteApps",
    "autocompleteStyle",
    "autocompletePlayground",
    "autocompleteStats",
    "dictation",
    "agents",
    "skills",
    "usage",
    "sessions",
    "worktrees",
    "openIn",
    "archive",
    "automation",
    "projects",
    "pullRequests",
    "chats",
    "connections",
    "iphone",
    "machines",
    "privacy",
    "permissions",
    "activityLog",
    "maintenance",
    "about",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_said_in_words_become_the_settings_options() {
        let web = entry(" Web_Search ").unwrap();
        assert_eq!(value("uit", web).as_deref(), Some("off"));
        assert_eq!(value("Ja", web).as_deref(), Some("on"));
        assert_eq!(value("maybe", web), None);
        assert_eq!(value("Engels", entry("app_language").unwrap()).as_deref(), Some("en"));
        assert_eq!(value("auto", entry("answer_language").unwrap()).as_deref(), Some("auto"));
        assert_eq!(value("auto", entry("energy_mode").unwrap()).as_deref(), Some("automatic"));
        assert_eq!(value("zwevend", entry("bar_placement").unwrap()).as_deref(), Some("floating"));
        assert_eq!(value("speels", entry("nook_style").unwrap()).as_deref(), Some("playful"));
        assert_eq!(value("donker", entry("theme").unwrap()).as_deref(), Some("dark"));
        assert_eq!(value("detailed", entry("notices_agents").unwrap()).as_deref(), Some("card"));
        assert_eq!(value("compact", entry("notices_agents").unwrap()).as_deref(), Some("strip"));
        assert_eq!(value("alleen in de lijst", entry("notices_chats").unwrap()).as_deref(), Some("off"));
        assert_eq!(value("klingon", entry("app_language").unwrap()), None);
        assert!(entry("provider").is_none(), "the brain is never changed from the chat");
        assert!(entry("nook_access").is_none(), "locked settings are never changeable");
        assert!(locked_entry("brain").is_some());
        assert!(locked_entry("kept_on_this_device").is_some());
    }

    #[test]
    fn case_insensitive_choices_zero_words_and_text_patterns_work() {
        assert_eq!(value("blueorange", entry("diff_colors").unwrap()).as_deref(), Some("blueOrange"));
        assert_eq!(value("HIDESUCCEEDED", entry("timeline_detail").unwrap()).as_deref(), Some("hideSucceeded"));
        assert_eq!(value("toplevel", entry("worktree_submodules").unwrap()).as_deref(), Some("topLevel"));
        assert_eq!(value("never", entry("auto_archive_days").unwrap()).as_deref(), Some("0"));
        assert_eq!(value("nooit", entry("worktree_cleanup_days").unwrap()).as_deref(), Some("0"));
        assert_eq!(value("off", entry("auto_compact_tokens").unwrap()).as_deref(), Some("0"));
        assert_eq!(value("geen", entry("max_working_sessions").unwrap()).as_deref(), Some("0"));

        let bday = entry("birthday").unwrap();
        assert_eq!(value("05-14", bday).as_deref(), Some("05-14"));
        assert_eq!(value("none", bday).as_deref(), Some(""));
        assert_eq!(value("13-01", bday), None);
        assert_eq!(value("may 14", bday), None);

        let prefix = entry("branch_prefix").unwrap();
        assert_eq!(value("feat-team", prefix).as_deref(), Some("feat-team"));
        assert_eq!(value("empty", prefix).as_deref(), Some(""));
        assert_eq!(value("with space", prefix), None);
    }

    #[test]
    fn mac_key_aliases_resolve_to_tauri_entries() {
        assert_eq!(entry("notch_placement").map(|e| e.id), Some("bar_placement"));
        assert_eq!(entry("show_notch").map(|e| e.id), Some("show_bar"));
        assert_eq!(entry("notch_on_all_screens").map(|e| e.id), Some("bar_on_all_screens"));
        assert_eq!(entry("appearance_mode").map(|e| e.id), Some("theme"));
        assert_eq!(entry("browser_sign_in_policy").map(|e| e.id), Some("browser_sign_in"));
    }

    #[test]
    fn reading_and_writing_go_through_the_same_ids() {
        let mut state = CatalogState::default();
        for e in ENTRIES {
            let values: Vec<String> = match e.kind {
                Kind::Toggle => vec!["on".into(), "off".into()],
                Kind::Choice(vals) => vals.iter().map(|v| v.to_string()).collect(),
                Kind::Text(_) => match e.id {
                    "birthday" => vec!["05-14".into(), String::new()],
                    "branch_prefix" => vec!["acme".into(), "dev".into()],
                    _ => vec!["test".into()],
                },
            };
            for val in values {
                apply_in(&mut state, e.id, &val);
                assert_eq!(current_in(&state, e.id), val, "{} = {val}", e.id);
            }
        }
        // Empty branch_prefix normalizes to the default prefix "nook".
        apply_in(&mut state, "branch_prefix", "");
        assert_eq!(current_in(&state, "branch_prefix"), "nook");
    }

    #[test]
    fn locked_settings_read_all_entries_and_never_overlap_changeable() {
        let mut state = CatalogState::default();
        state.trusted_projects = vec![("nook".into(), 2), ("web".into(), 1)];
        state.settings.never_read_apps = vec!["1password".into()];
        state.workspace.agent_instructions = "Always run tests.".into();
        for item in LOCKED {
            assert!(entry(item.id).is_none(), "locked setting {} must not be changeable", item.id);
            assert!(SECTIONS.contains(&item.section), "locked {} points to unknown section {}", item.id, item.section);
            let val = locked_value(&state, item.id);
            assert!(!val.is_empty(), "empty locked_value for {}", item.id);
        }
        assert_eq!(locked_value(&state, "trusted_project_commands"), "nook: 2, web: 1");
        assert_eq!(locked_value(&state, "never_read_apps"), "1password");
        assert_eq!(locked_value(&state, "agent_instructions"), "\"Always run tests.\"");
    }

    #[test]
    fn overview_filters_by_query_and_host_section() {
        let state = CatalogState::default();
        let all = overview_filtered(&state, "", None);
        assert!(all.contains("# Settings you can change with change_setting"));
        assert!(all.contains("# Only the user changes these"));
        assert!(all.contains("# Settings pages (open_settings with section)"));
        assert!(all.contains("trusted_project_commands = (none)"));

        let worktree = overview_filtered(&state, "worktree", None);
        assert!(worktree.contains("branch_prefix = "));
        assert!(worktree.contains("worktree_root = "));
        assert!(worktree.contains("worktrees: Worktrees:"));
        assert!(!worktree.contains("app_language = "));

        // Filtering by host page "sessions" includes its sub-pages ("worktrees", "openIn", "archive").
        let sessions = overview_filtered(&state, "", Some("sessions"));
        assert!(sessions.contains("default_agent = "));
        assert!(sessions.contains("branch_prefix = "));
        assert!(sessions.contains("browser_sign_in = "));
        assert!(sessions.contains("archive: Archive:"));
        assert!(!sessions.contains("app_language = "));

        let none = overview_filtered(&state, "zzzz_nonexistent_xyz", None);
        assert!(none.starts_with("No setting or Settings page matches"));
    }

    #[test]
    fn open_target_prefers_setting_over_section() {
        assert_eq!(target("general", "branch_prefix"), ("worktrees", Some("Branch prefix")));
        assert_eq!(target("general", "auto_resume_limited"), ("sessions", Some("Resume automatically once a usage limit resets")));
        assert_eq!(target("privacy", ""), ("privacy", None));
        assert_eq!(target("unknown", ""), ("start", None));
    }

    #[test]
    fn notices_agents_keeps_agent_notice_and_notice_rules_in_sync() {
        let mut settings = Settings::default();
        apply(&mut settings, "notices_agents", "strip");
        assert_eq!(settings.agent_notice, "compact");
        assert_eq!(settings.notice_rules.style(NoticeSource::Agents), NoticeStyle::Strip);
        apply(&mut settings, "notices_agents", "off");
        assert_eq!(settings.agent_notice, "off");
        assert_eq!(settings.notice_rules.style(NoticeSource::Agents), NoticeStyle::Off);
        apply(&mut settings, "notices_agents", "card");
        assert_eq!(settings.agent_notice, "detailed");
        assert_eq!(settings.notice_rules.style(NoticeSource::Agents), NoticeStyle::Card);
    }

    #[test]
    fn custom_nook_look_reports_custom() {
        let mut settings = Settings::default();
        settings.nook_look.gloss = false;
        assert_eq!(current(&settings, "nook_style"), "custom");
        apply(&mut settings, "nook_style", "minimal");
        assert_eq!(current(&settings, "nook_style"), "minimal");
    }

    #[test]
    fn a_result_holds_the_old_value_for_undo() {
        let line = result("web_search", "off", "on");
        assert_eq!(line, "web_search: off (was on)");
        assert_eq!(previous(&line).as_deref(), Some("on"));
        assert_eq!(previous("nothing here"), None);
    }

    #[test]
    fn every_section_page_and_entry_is_known_to_the_settings_window() {
        let pages = include_str!("../../src/lib/settings-pages.ts");
        let start = pages.find("export const settingsSections = [").expect("settingsSections array");
        let rest = &pages[start..];
        let end = rest.find("] as const;").expect("settingsSections end");
        let block = &rest[..end];
        let ui_sections: Vec<&str> = block.split('"').skip(1).step_by(2).collect();
        assert_eq!(SECTIONS, ui_sections.as_slice(), "SECTIONS must match settingsSections in settings-pages.ts");
        let page_ids: Vec<&str> = PAGES.iter().map(|p| p.id).collect();
        assert_eq!(page_ids, ui_sections, "PAGES must match settingsSections in settings-pages.ts");
        for e in ENTRIES {
            assert!(SECTIONS.contains(&e.section), "{} points to unknown Settings subject {}", e.id, e.section);
        }
        for item in LOCKED {
            assert!(SECTIONS.contains(&item.section), "{} points to unknown Settings subject {}", item.id, item.section);
        }
    }
}
