//! Nook's own settings from the chat and coding agents (the Mac's `AppModel+SettingsTools`): "turn web search off",
//! "answer in English", "open the settings of my connections". The brain and agents read them with `get_settings` and
//! propose a change with `change_setting`; a change always waits for the user's click, is written to the audit log by
//! the plan runner, and can be undone ("undo that"). Which settings qualify is `nook_core::settings_catalog`.

use nook_core::brain::LoopTool;
use nook_core::i18n::{tr, trf};
use nook_core::settings_catalog::{self as catalog, Entry, Kind};
use nook_core::workspace::models::RunProvider;
use serde_json::{json, Value};
use tauri::Manager as _;

use super::{text, ToolCtx, ToolSource};
use crate::services::Services;
use crate::state::AppState;

pub struct SettingsTools;

const GET: &str = "get_settings";
const CHANGE: &str = "change_setting";
const OPEN: &str = "open_settings";

/// The setting's name in the user's language, for the approval card.
fn name(id: &str) -> &'static str {
    match id {
        "app_language" => tr("Taal van Nook", "Nook's language"),
        "answer_language" => tr("Taal van de antwoorden", "Answer language"),
        "nook_style" => tr("Stijl van Nook", "Nook's style"),
        "theme" => tr("Weergave", "Look"),
        "bar_placement" => tr("Plek van de balk", "Where the bar sits"),
        "show_bar" => tr("Nook in de balk", "Nook in the bar"),
        "bar_on_all_screens" => tr("Balk op elk scherm", "Bar on every screen"),
        "hide_when_idle" => tr("Verbergen als er niets is", "Hide when idle"),
        "open_on_hover" => tr("Openen bij aanwijzen", "Open on hover"),
        "open_window_at_launch" => tr("Hoofdvenster openen bij opstarten", "Open main window at launch"),
        "energy_mode" => tr("Energie", "Energy"),
        "web_search" => tr("Zoeken op het web", "Web search"),
        "think_along" => tr("Meedenken", "Think Along"),
        "track_screens" => tr("Schermen lezen", "Read the screens"),
        "screens_with_every_question" => tr("Schermen bij elke vraag", "Screens with every question"),
        "speak_answers" => tr("Antwoorden voorlezen", "Read answers aloud"),
        "wake_word" => tr("Hey Nook", "Hey Nook"),
        "dictation" => tr("Dicteren", "Dictation"),
        "agent_sounds" => tr("Geluiden van agents", "Agent sounds"),
        "notices_agents" => tr("Meldingen van agents", "Agent notices"),
        "notices_chats" => tr("Meldingen van chats", "Chat notices"),
        "notices_nook" => tr("Meldingen van Nook", "Nook notices"),
        "notices_suggestions" => tr("Meldingen van Meedenken", "Think Along notices"),
        "use_memory" => tr("Geheugen gebruiken", "Use memory"),
        "learn_from_chats" => tr("Leren van gesprekken", "Learn from conversations"),
        "online_lyrics" => tr("Songteksten online", "Online lyrics"),
        // Appearance
        "density" => tr("Dichtheid", "Density"),
        "diff_colors" => tr("Kleuren van wijzigingen", "Diff colors"),
        "render_math" => tr("Wiskunde netjes tonen", "Show math typeset"),
        "rich_composer" => tr("Opgemaakte Markdown tijdens typen", "Styled Markdown while typing"),
        "buddy_moments" => tr("Momentjes van Nook", "Nook's own moments"),
        "buddy_tone" => tr("Toon van Nooks momentjes", "Tone of Nook's moments"),
        "birthday" => tr("Je verjaardag", "Your birthday"),
        // Meetings and screen sharing
        "quiet_while_sharing" => tr("Tijdens scherm delen", "While sharing your screen"),
        "quiet_in_meetings" => tr("Tijdens vergaderingen", "During meetings"),
        "quiet_use_calendar" => tr("Afspraken in je agenda tellen als vergadering", "Calendar events count as meetings"),
        "hide_from_captures" => tr("Nook buiten opnames houden", "Leave Nook out of captures"),
        "show_in_screenshots" => tr("Nook in schermafbeeldingen", "Nook in screenshots"),
        "quiet_while_watching" => tr("Stil over de sessie die je bekijkt", "Quiet about the session you watch"),
        // Assistant, Brain, Connections
        "selection_ask" => tr("Vragen over geselecteerde tekst", "Ask about selected text"),
        "suggest_chat_actions" => tr("Acties voorstellen in gesprekken", "Suggest actions in conversations"),
        "evidence_first" => tr("Eerst citaten, dan antwoord", "Answer from quotes first"),
        "check_answers" => tr("Antwoorden nakijken met bronnen", "Check answers against sources"),
        "music_history" => tr("Luistergeschiedenis bewaren", "Keep listening history"),
        // Autocomplete and dictation
        "autocomplete" => tr("Automatisch aanvullen", "Autocomplete"),
        "autocomplete_max_words" => tr("Woorden per suggestie", "Words per suggestion"),
        "autocomplete_mid_line" => tr("Suggesties midden in een zin", "Suggest mid-sentence"),
        "autocomplete_menu_bar_count" => tr("Bespaarde woorden in het systeemvak", "Words saved in the tray"),
        "composer_suggestions" => tr("Suggesties in Nooks invoervelden", "Suggestions in Nook's composers"),
        "autocomplete_learn" => tr("Je schrijfstijl leren", "Learn your writing"),
        "autocomplete_emoji" => tr("Emoji-suggesties", "Emoji suggestions"),
        "dictation_cleanup" => tr("Dictaat opschonen", "Clean up dictation"),
        "dictation_prompt_mode" => tr("Prompts voor agents dicteren", "Dictate prompts for agents"),
        "dictation_history" => tr("Dicteergeschiedenis bewaren", "Keep dictation history"),
        // Coding agents and sessions
        "default_agent" => tr("Agent voor nieuwe sessies", "Agent for new sessions"),
        "default_mode" => tr("Modus voor nieuwe sessies", "Mode for new sessions"),
        "default_isolation" => tr("Waar nieuwe sessies werken", "Where new sessions work"),
        "online_model_list" => tr("Nieuwe modellenlijst online ophalen", "Fresh model list online"),
        "steer_by_default" => tr("Berichten sturen een werkende agent bij", "Messages steer a working agent"),
        "max_working_sessions" => tr("Sessies tegelijk aan het werk", "Sessions working at once"),
        "timeline_detail" => tr("Detail van de tijdlijn", "Timeline detail"),
        "screen_reader_announcements" => tr("Meldingen voor schermlezer", "Screen reader announcements"),
        "auto_titles" => tr("Geschreven sessietitels", "Written session titles"),
        "suggest_next_prompt" => tr("Volgend bericht voorstellen", "Suggest the next message"),
        "auto_archive_days" => tr("Ongebruikte sessies archiveren", "Archive unused sessions"),
        "opencode_server" => tr("OpenCode via zijn server", "OpenCode over its server"),
        "show_cost" => tr("Kosten van agents tonen", "Show agent costs"),
        "idle_compaction" => tr("Stille sessies samenvatten", "Summarize idle sessions"),
        "auto_compact_tokens" => tr("Grote sessies samenvatten", "Summarize large sessions"),
        "provider_traffic_log" => tr("Verkeerslog van agents", "Agent traffic log"),
        // Projects, worktrees and pull requests
        "branch_prefix" => tr("Voorvoegsel van branches", "Branch prefix"),
        "fast_worktrees" => tr("Snelle worktrees", "Fast worktrees"),
        "worktree_submodules" => tr("Submodules in worktrees", "Submodules in worktrees"),
        "auto_pull_default_branch" => tr("Hoofdbranch bijwerken", "Keep the default branch up to date"),
        "clone_host_layout" => tr("Klonen in host/eigenaar/repo", "Clone into host/owner/repo"),
        "worktree_cleanup_on_merge" => tr("Worktrees opruimen na een merge", "Remove worktrees after a merge"),
        "worktree_cleanup_days" => tr("Worktrees opruimen na afronden", "Remove worktrees after settling"),
        "worktree_cleanup_inactive_days" => tr("Onaangeroerde worktrees opruimen", "Remove untouched worktrees"),
        "worktree_cleanup_unchanged" => tr("Worktrees zonder wijzigingen opruimen", "Remove worktrees without changes"),
        "worktree_cleanup_on_delete" => tr("Worktree opruimen met de sessie", "Remove worktree with its session"),
        "worktree_keep_when" => tr("Worktree bewaren als", "Keep a worktree when"),
        "commit_style" => tr("Stijl van commits", "Commit style"),
        "no_agent_credits" => tr("Geen agent-credits in commits", "No agent credits in commits"),
        "strip_agent_credits" => tr("Agent-credits verwijderen bij commit of merge", "Strip agent credits on commit or merge"),
        "browser_sign_in" => tr("Inloggen in browsers", "Sign-ins in browsers"),
        _ => tr("Instelling", "Setting"),
    }
}

/// A value in words: "on", "off", "English", "floating on screen", "a system notification".
fn value_label(value: &str, entry: &Entry) -> String {
    if matches!(entry.kind, Kind::Text(_)) {
        return if value.is_empty() { "—".into() } else { value.into() };
    }
    if entry.id == "default_agent" {
        if let Some(provider) = RunProvider::ALL.into_iter().find(|p| p.id() == value) {
            return provider.display_name().into();
        }
    }
    if let Kind::Choice(options) = entry.kind {
        if options.contains(&"0") && value == "0" {
            return tr("uit", "off").into();
        }
    }
    let is_notice = entry.id.starts_with("notices_");
    match value {
        "on" => tr("aan", "on").into(),
        "off" if is_notice => tr("alleen in de lijst", "only in the list").into(),
        "off" => tr("uit", "off").into(),
        "auto" => tr("de taal van de vraag", "the question's language").into(),
        "top" => tr("bovenaan het scherm", "at the top of the screen").into(),
        "floating" => tr("zwevend op het scherm", "floating on screen").into(),
        "minimal" => tr("minimaal", "minimal").into(),
        "classic" => tr("klassiek", "classic").into(),
        "playful" => tr("speels", "playful").into(),
        "custom" => tr("eigen mix", "custom").into(),
        "system" if is_notice => tr("een systeemmelding", "a system notification").into(),
        "system" => tr("zoals het systeem", "like the system").into(),
        "light" => tr("licht", "light").into(),
        "dark" => tr("donker", "dark").into(),
        "automatic" => tr("automatisch", "automatic").into(),
        "saver" => tr("zuinig", "saver").into(),
        "full" => tr("volle kracht", "full power").into(),
        "card" | "detailed" => tr("een kaart", "a card").into(),
        "strip" => tr("één regel", "one line").into(),
        "compact" if is_notice => tr("één regel", "one line").into(),
        "compact" => tr("compact", "compact").into(),
        "comfortable" => tr("normaal", "comfortable").into(),
        "spacious" => tr("ruim", "spacious").into(),
        "redGreen" => tr("rood en groen", "red and green").into(),
        "blueOrange" => tr("blauw en oranje", "blue and orange").into(),
        "calm" => tr("rustig", "calm").into(),
        "warm" => tr("warm", "warm").into(),
        "normal" => tr("gewoon door", "normal").into(),
        "quiet" => tr("stil", "quiet").into(),
        "hideFromShare" => tr("stil en uit het delen", "quiet and left out of sharing").into(),
        "hide" => tr("verborgen", "hidden").into(),
        "agent" => tr("agent", "agent").into(),
        "plan" => tr("plan", "plan").into(),
        "folder" => tr("projectmap", "project folder").into(),
        "worktree" => tr("worktree", "worktree").into(),
        "everything" => tr("alles", "everything").into(),
        "hideSucceeded" => tr("zonder geslaagde tools", "without succeeded tools").into(),
        "noTools" => tr("zonder tools", "without tools").into(),
        "zen" => "zen".into(),
        "replies" => tr("alleen antwoorden", "replies only").into(),
        "recursive" => tr("alle, recursief", "all, recursively").into(),
        "topLevel" => tr("alleen het bovenste niveau", "top level only").into(),
        "skip" => tr("overslaan", "skip").into(),
        "uncommittedChanges" => tr("niet-gecommitte wijzigingen", "uncommitted changes").into(),
        "anyLocalFiles" => tr("alle lokale bestanden", "any local files").into(),
        "editedTrackedFiles" => tr("bewerkte gevolgde bestanden", "edited tracked files").into(),
        "standard" => tr("standaard", "standard").into(),
        "conventional" => "Conventional Commits".into(),
        "repository" => tr("stijl van de repository", "repository's own style").into(),
        "ask" => tr("vragen", "ask").into(),
        "keep" => tr("bewaren", "keep").into(),
        "forget" => tr("vergeten", "forget").into(),
        "en" => "English".into(),
        "nl" => "Nederlands".into(),
        "de" => "Deutsch".into(),
        "fr" => "Français".into(),
        "es" => "Español".into(),
        other => other.into(),
    }
}

fn raw_value(input: &Value) -> String {
    match &input["value"] {
        Value::Bool(b) => if *b { "on" } else { "off" }.into(),
        Value::Number(n) => n.to_string(),
        _ => text(input, "value"),
    }
}

fn change_schema() -> Value {
    json!({"type": "object", "properties": {
        "setting": {"type": "string", "enum": catalog::ids(), "description": "Which setting."},
        "value": {"type": "string", "description": "on or off for a switch; for a choice one of its options; for a text a value matching its pattern (see get_settings)."}
    }, "required": ["setting", "value"]})
}

/// "Hey Nook" listens through Windows' own speech recognition; elsewhere it cannot be switched on.
fn wake_word_supported() -> bool {
    cfg!(windows)
}

fn read_state(app: &tauri::AppHandle) -> catalog::CatalogState {
    let settings = app.state::<AppState>().settings();
    let services = app.state::<Services>();
    let flow = services.flow.lock().unwrap_or_else(|e| e.into_inner()).settings.clone();
    let prefs = services.prefs();
    let (workspace, trusted_projects) = match app.try_state::<crate::workspace::WorkspaceState>() {
        Some(ws) => (crate::agents::lock(&ws.settings).clone(), ws.manager.script_trust().project_counts()),
        None => (Default::default(), Vec::new()),
    };
    let automation = match app.try_state::<crate::workspace::automation::AutomationState>() {
        Some(auto) => auto.settings(),
        None => Default::default(),
    };
    catalog::CatalogState { settings, workspace, automation, flow, prefs, trusted_projects }
}

/// Percent-encodes characters that could break a `settings:<section>#<title>` fragment.
fn encode_fragment(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for byte in s.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(byte as char),
            b => {
                use std::fmt::Write as _;
                let _ = write!(out, "%{b:02X}");
            }
        }
    }
    out
}

#[async_trait::async_trait]
impl ToolSource for SettingsTools {
    fn id(&self) -> &'static str {
        "settings"
    }

    fn is_source(&self) -> bool {
        false
    }

    fn tools(&self, ctx: &ToolCtx) -> Vec<LoopTool> {
        let app = ctx.app.clone();
        vec![
            LoopTool::read(
                GET,
                "Reads Nook's own settings (instellingen, Einstellungen, réglages, ajustes) with their current values and the options each one takes, the ones only the user changes by hand, and a map of every Settings page with what it holds. Pass query (words such as \"worktree\", \"dark\", \"notifications\") or section to narrow it down. Use it before change_setting, or when the user or an agent asks how Nook is set up or where something is.",
                json!({"type": "object", "properties": {
                    "query": {"type": "string", "description": "Words to look for in the settings and pages; leave out for everything."},
                    "section": {"type": "string", "enum": catalog::SECTIONS, "description": "Only this Settings page."}
                }, "required": []}),
                move |input: Value| {
                    let app = app.clone();
                    async move {
                        let state = read_state(&app);
                        let query = text(&input, "query");
                        let section = text(&input, "section");
                        let section = (!section.is_empty()).then_some(section.as_str());
                        Ok(catalog::overview_filtered(&state, &query, section))
                    }
                },
            ),
            LoopTool::action(
                CHANGE,
                "Changes one of Nook's own settings for the user: languages, look and theme, the bar, notifications and quiet modes, the assistant, memory, autocomplete and dictation, coding agent sessions (default agent, mode, timeline, compaction, limits), worktrees, commits and pull requests, and more; get_settings lists every id with its options. Only when the user asks for it; the user approves every change with a click. One call per setting.",
                change_schema(),
            ),
            LoopTool::action(
                OPEN,
                "Opens Nook's Settings at a section, so the user can look or change something there themselves: brain, connections (koppelingen), agents, privacy, shortcuts, and more. With setting (an id from get_settings), the page goes to that setting's section and lights up its row when the row can be lit; the section then follows from it.",
                json!({"type": "object", "properties": {
                    "section": {"type": "string", "enum": catalog::SECTIONS, "description": "Which section to show."},
                    "setting": {"type": "string", "description": "Optional: a setting id from get_settings to show (its row lights up where it can)."}
                }, "required": []}),
            ),
        ]
    }

    fn summarize(&self, tool: &str, input: &Value) -> Option<String> {
        match tool {
            GET => Some(tr("Instellingen bekijken", "Read settings").into()),
            CHANGE => Some(match catalog::entry(&text(input, "setting")) {
                Some(entry) => {
                    let raw = raw_value(input);
                    let value = catalog::value(&raw, entry).map(|v| value_label(&v, entry)).unwrap_or(raw);
                    format!("{} → {value}", name(entry.id))
                }
                None => tr("Onbekende instelling", "Unknown setting").into(),
            }),
            OPEN => {
                let (section, _) = catalog::target(&text(input, "section"), &text(input, "setting"));
                let label = catalog::page_info(section).map(|p| p.title).unwrap_or(section);
                Some(trf("Instellingen openen: {section}", "Open Settings: {section}", &[("section", &label)]))
            }
            _ => None,
        }
    }

    async fn execute(&self, ctx: &ToolCtx, tool: &str, input: &Value) -> Option<Result<String, String>> {
        match tool {
            CHANGE => Some(change(&ctx.app, input)),
            OPEN => Some(open(&ctx.app, input)),
            _ => None,
        }
    }
}

fn change(app: &tauri::AppHandle, input: &Value) -> Result<String, String> {
    let entry: &Entry = catalog::entry(&text(input, "setting"))
        .ok_or_else(|| tr("Die instelling kan Nook niet aanpassen.", "Nook cannot change that setting.").to_string())?;
    let raw = raw_value(input);
    let value = catalog::value(&raw, entry)
        .ok_or_else(|| trf("‘{value}’ past niet bij deze instelling.", "“{value}” does not fit this setting.", &[("value", &raw)]))?;
    if entry.id == "wake_word" && value == "on" && !wake_word_supported() {
        return Err(tr("‘Hey Nook’ werkt nog alleen op Windows.", "“Hey Nook” only works on Windows for now.").into());
    }
    let mut state = read_state(app);
    let old = catalog::current_in(&state, entry.id);
    catalog::apply_in(&mut state, entry.id, &value);
    match catalog::storage(entry.id) {
        catalog::Storage::Flow => {
            crate::commands::services::save_flow_settings(app.clone(), app.state::<Services>(), state.flow);
        }
        catalog::Storage::ServicePrefs => {
            crate::commands::services::save_services_prefs(app.clone(), app.state::<Services>(), state.prefs);
        }
        catalog::Storage::Automation => {
            if let Some(auto) = app.try_state::<crate::workspace::automation::AutomationState>() {
                crate::commands::automation::automation_save_settings(app.clone(), auto, state.automation);
            }
        }
        catalog::Storage::Workspace => {
            if let Some(ws) = app.try_state::<crate::workspace::WorkspaceState>() {
                crate::commands::workspace::workspace_save_settings(app.clone(), ws, state.workspace);
            }
        }
        catalog::Storage::Settings => {
            // The same path as saving in Settings, so the tray, the bar and every window follow.
            crate::commands::save_settings(app.clone(), app.state::<AppState>(), state.settings);
        }
    }
    Ok(catalog::result(entry.id, &value, &old))
}

fn open(app: &tauri::AppHandle, input: &Value) -> Result<String, String> {
    let (section, highlight) = catalog::target(&text(input, "section"), &text(input, "setting"));
    let route = match highlight {
        Some(title) => format!("settings:{section}#{}", encode_fragment(title)),
        None => format!("settings:{section}"),
    };
    #[cfg(desktop)]
    crate::platform::desktop::show_main(app, &route);
    #[cfg(not(desktop))]
    let _ = (app, route);
    let label = catalog::page_info(section).map(|p| p.title).unwrap_or(section);
    Ok(format!("Opened Settings at {label}."))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_catalog_entry_has_a_specific_name_and_labels_for_its_values() {
        let fallback = name("unknown_setting_id");
        for entry in catalog::ENTRIES {
            assert_ne!(name(entry.id), fallback, "missing name() for {}", entry.id);
            match entry.kind {
                Kind::Toggle => {
                    assert!(!value_label("on", entry).is_empty());
                    assert!(!value_label("off", entry).is_empty());
                }
                Kind::Choice(values) => {
                    for v in values {
                        assert!(!value_label(v, entry).is_empty(), "empty label for {} = {v}", entry.id);
                    }
                }
                Kind::Text(_) => {
                    assert_eq!(value_label("", entry), "—");
                    assert_eq!(value_label("nook", entry), "nook");
                }
            }
        }
        let theme = catalog::entry("theme").unwrap();
        let notices = catalog::entry("notices_agents").unwrap();
        assert_ne!(value_label("system", theme), value_label("system", notices));
        let web = catalog::entry("web_search").unwrap();
        assert_ne!(value_label("off", web), value_label("off", notices));
        let density = catalog::entry("density").unwrap();
        assert_ne!(value_label("compact", density), value_label("compact", notices));
    }

    #[test]
    fn fragment_encoding_preserves_ascii_and_encodes_spaces_and_quotes() {
        assert_eq!(encode_fragment("Branch prefix"), "Branch%20prefix");
        assert_eq!(encode_fragment("App language"), "App%20language");
    }
}
