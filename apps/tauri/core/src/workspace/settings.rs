//! Voorkeuren van de werkruimte (`WorkspaceSettings` op de Mac), in een eigen bestand `workspace-settings.json` naast
//! de andere gegevens van Nook. Geen geheimen: die staan alleen in de `SecretStore`.

use std::collections::BTreeMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use super::models::{ExecutionMode, IsolationMode, NewRunConfig, PermissionPolicy, RunProvider};

/// What was chosen for one agent in one folder.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderAgentChoice {
    pub profile_id: String,
    /// Empty: the agent's own default.
    pub model: String,
    /// `None`: the agent's own default, also when another folder has a level.
    pub effort: Option<String>,
}

/// Normalizes a browser sign-in retention policy (`BrowserSignInPolicy` on macOS: `"ask"`, `"keep"`, `"forget"`,
/// also accepting the macOS stored values `"on"` and `"off"`).
pub fn normalize_browser_sign_in_policy(raw: &str) -> Option<String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "ask" => Some("ask".into()),
        "keep" | "on" => Some("keep".into()),
        "forget" | "off" => Some("forget".into()),
        _ => None,
    }
}

/// What one project sets for itself (Settings › Projects & pull requests › Projects, `ProjectOverrides` on the Mac):
/// every value `None` follows the setting for all projects ("Inherited"). Kept per cleaned-up project path.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ProjectOverride {
    /// The name the project shows under instead of its folder's.
    pub name: Option<String>,
    pub provider: Option<RunProvider>,
    pub mode: Option<ExecutionMode>,
    pub permission: Option<PermissionPolicy>,
    pub isolation: Option<IsolationMode>,
    pub branch_prefix: Option<String>,
    /// Whether Nook's automatic worktree cleanup rules apply to this project (`None` = Inherited, `Some(true)` = On, `Some(false)` = Off).
    pub worktree_cleanup: Option<bool>,
    /// Whether this project's browsers keep sign-ins (`None` = Inherited, `Some("ask" | "keep" | "forget")`).
    pub browser_sign_ins: Option<String>,
    /// Rules for this project's session titles, used instead of the ones for all projects.
    pub title_instructions: Option<String>,
    /// Instructions every agent in this project gets, instead of the ones for all projects.
    pub agent_instructions: Option<String>,
    /// Per-project override for auto-pulling the default branch (`None` = Inherited, `Some(true)` = On, `Some(false)` = Off).
    pub auto_pull: Option<bool>,
    /// Per-project override for worktree submodules (`None` = Inherited, `Some("recursive" | "topLevel" | "skip")`).
    pub submodules: Option<String>,
    /// Coding agent ids disabled for this project (empty = all agents enabled).
    pub agents_off: Vec<String>,
    /// Stored project icon (`"emoji:🚀"`, `"monogram:NK:mint"`, `"image:/abs/path.png"`).
    pub icon: Option<String>,
    /// Archived: kept, but no longer offered in the lists (`ArchivedProjectsSection`).
    pub archived: bool,
}

impl ProjectOverride {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// Fills any unset fields from `incoming`; what this project already set for itself wins.
    pub fn merge_from(&mut self, incoming: ProjectOverride) {
        if self.name.is_none() {
            self.name = incoming.name;
        }
        if self.provider.is_none() {
            self.provider = incoming.provider;
        }
        if self.mode.is_none() {
            self.mode = incoming.mode;
        }
        if self.permission.is_none() {
            self.permission = incoming.permission;
        }
        if self.isolation.is_none() {
            self.isolation = incoming.isolation;
        }
        if self.branch_prefix.is_none() {
            self.branch_prefix = incoming.branch_prefix;
        }
        if self.worktree_cleanup.is_none() {
            self.worktree_cleanup = incoming.worktree_cleanup;
        }
        if self.browser_sign_ins.is_none() {
            self.browser_sign_ins = incoming.browser_sign_ins;
        }
        if self.title_instructions.is_none() {
            self.title_instructions = incoming.title_instructions;
        }
        if self.agent_instructions.is_none() {
            self.agent_instructions = incoming.agent_instructions;
        }
        if self.auto_pull.is_none() {
            self.auto_pull = incoming.auto_pull;
        }
        if self.submodules.is_none() {
            self.submodules = incoming.submodules;
        }
        if self.agents_off.is_empty() {
            self.agents_off = incoming.agents_off;
        }
        if self.icon.is_none() {
            self.icon = incoming.icon;
        }
        if !self.archived {
            self.archived = incoming.archived;
        }
    }
}

/// A project's values for a new session, with which of them it sets itself.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectDefaults {
    pub provider: RunProvider,
    pub mode: ExecutionMode,
    pub permission: PermissionPolicy,
    pub isolation: IsolationMode,
    pub branch_prefix: String,
    pub worktree_cleanup: bool,
    pub browser_sign_ins: String,
    pub title_instructions: String,
    pub agent_instructions: String,
    pub auto_pull: bool,
    pub submodules: String,
    pub agents_off: Vec<String>,
    pub icon: Option<String>,
    /// The fields this project sets itself ("provider", "mode", …); the others are inherited.
    pub own: Vec<&'static str>,
}

/// What the new-session composer last chose in one folder (`FolderChoices` on the Mac).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderChoices {
    pub provider: RunProvider,
    pub mode: ExecutionMode,
    pub permission: PermissionPolicy,
    pub isolation: IsolationMode,
    /// Per agent, so going back to it in this folder finds its account, model and effort again.
    #[serde(default)]
    pub agents: BTreeMap<String, FolderAgentChoice>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WorkspaceSettings {
    pub default_provider: RunProvider,
    /// Voorgesteld model per agent (leeg: de standaard van de agent).
    pub default_models: BTreeMap<String, String>,
    /// Reasoning effort per agent for new sessions (absent: the agent's own default).
    pub default_efforts: BTreeMap<String, String>,
    /// The account last chosen per agent, so a new session starts with it again.
    pub default_profiles: BTreeMap<String, String>,
    pub default_mode: ExecutionMode,
    pub default_isolation: IsolationMode,
    pub default_permission: PermissionPolicy,
    /// Waar nieuwe worktrees komen: `<map>/<repository>/<branch>`. Leeg: `~/.nook/worktrees`.
    pub worktree_root: String,
    /// Sessies die zo lang niet gebruikt zijn, worden vanzelf gearchiveerd. 0 = nooit.
    pub auto_archive_days: u32,
    /// Kosten tonen die de agent zelf meldt.
    pub show_cost: bool,
    /// Coding-agents mogen Nooks terminal, browser en pull requests gebruiken via de werkruimte-brug.
    pub agent_tools: bool,
    /// Een bericht terwijl een agent werkt, stuurt de beurt bij (Ctrl+Enter zet het in de wachtrij); uit: andersom.
    pub steer_by_default: bool,
    /// Een sessie die op een gebruikslimiet stopte, gaat vanzelf verder zodra de limiet vrij is (standaard aan).
    pub auto_resume_limited: bool,
    /// A session that quitting or restarting Nook stopped goes on by itself when Nook opens again (`continueAfterRelaunch`).
    pub continue_after_relaunch: bool,
    pub last_project: String,
    /// Favorite project folders: shown at the top of the project menu and never evicted.
    pub favorite_projects: Vec<String>,
    /// Eerder gekozen projecten, nieuwste eerst.
    pub recent_projects: Vec<String>,
    /// The composer's last choices per folder, on top of the `default_*` values above.
    pub folder_choices: BTreeMap<String, FolderChoices>,
    /// What every branch Nook names for a new worktree starts with ("nook" → "nook/fix-login-3fa2"; Settings ›
    /// Sessions › Worktrees, `ws.branchPrefix` on the Mac). Cleaned up by `models::normalized_branch_prefix`.
    pub branch_prefix: String,
    /// Keep what Nook and each agent send each other, to replay a bug (`traffic::Recorder`); off by default.
    pub keep_traffic: bool,
    /// Instructions every agent gets at launch, in every project that does not set its own (`agentInstructions`).
    pub agent_instructions: String,
    /// The editor a session's folder opens in (`open_in::CANDIDATES`); empty: the file manager.
    pub editor: String,
    /// What each project sets for itself, by cleaned-up path.
    pub project_overrides: BTreeMap<String, ProjectOverride>,
    /// "Check for new models online" (`ws.onlineModelList`): the model list comes fresh from Nook's repository.
    pub online_model_list: bool,
    /// At most this many sessions may work at once (`ws.maxWorkingSessions` on the Mac); `0` = no limit.
    #[serde(default)]
    pub max_working_sessions: u32,
    /// How much of the agent's work a session's timeline shows (`ws.timelineDetail` on the Mac): "everything",
    /// "hideSucceeded", "noTools" or "zen". Kept as text, so an unknown value falls back in the view
    /// (`lib/workspace/timeline-detail.ts`) instead of resetting every setting.
    pub timeline_detail: String,
    /// What a screen reader hears from the open session (`ws.screenReaderAnnouncements`): "off", "replies" or
    /// "everything" (`lib/workspace/announcements.ts`).
    pub screen_reader_announcements: String,
    /// Commit and pull request style (`ws.commitStyle` on macOS, AG-122).
    pub commit_style: super::commit_style::CommitStyle,
    /// Custom instructions for commit messages and PRs when `commit_style == Custom`.
    pub commit_instructions: String,
    /// Tell coding agents never to add AI co-author trailers or "Generated with …" lines (`agents.commits.noAgentCredits`).
    pub no_agent_credits: bool,
    /// Strip AI agent credits from commit/PR text Nook writes or merges (`agents.pr.stripAgentCredits`).
    pub strip_agent_credits: bool,
    /// Suggest a follow-up prompt in the empty session composer (`ws.suggestNextPrompt`, SV-65).
    pub suggest_next_prompt: bool,
    /// Per-kind text generator choice (`"titles"`, `"gitText"`, `"nextPrompt"` -> `"agent"` or `"api:<provider>:<model>"`).
    pub text_generators: BTreeMap<String, String>,
    /// MCP connector server names dismissed from the sign-in banner above the composer (`ConnectorSignIns.dismissed`, AG-31).
    pub dismissed_connector_sign_ins: Vec<String>,
    /// Summarize long idle sessions shortly before their prompt cache expires (`ws.idleCompaction`, AG-32).
    pub idle_compaction: bool,
    /// Automatically summarize a session once its context passes this token count (`ws.autoCompactTokens`, AG-32; `0` = off).
    pub auto_compact_tokens: u64,
    /// OpenCode 2.0.18+ through its own `opencode serve` HTTP + SSE server (`ws.openCodeServer`, AG-22).
    pub open_code_server: bool,
    /// Global browser sign-in retention policy (`ws.browserSignIns` on macOS: `"ask"`, `"keep"`, or `"forget"`).
    pub browser_sign_in_policy: String,
}

impl Default for WorkspaceSettings {
    fn default() -> Self {
        Self {
            default_provider: RunProvider::Claude,
            default_models: BTreeMap::new(),
            default_efforts: BTreeMap::new(),
            default_profiles: BTreeMap::new(),
            default_mode: ExecutionMode::Agent,
            default_isolation: IsolationMode::Worktree,
            default_permission: PermissionPolicy::AcceptEdits,
            worktree_root: String::new(),
            auto_archive_days: 0,
            show_cost: true,
            agent_tools: true,
            steer_by_default: true,
            auto_resume_limited: true,
            continue_after_relaunch: false,
            last_project: String::new(),
            favorite_projects: vec![],
            recent_projects: vec![],
            folder_choices: BTreeMap::new(),
            branch_prefix: super::models::DEFAULT_BRANCH_PREFIX.into(),
            keep_traffic: false,
            agent_instructions: String::new(),
            editor: String::new(),
            project_overrides: BTreeMap::new(),
            online_model_list: true,
            max_working_sessions: 0,
            timeline_detail: "everything".into(),
            screen_reader_announcements: "replies".into(),
            commit_style: super::commit_style::CommitStyle::Standard,
            commit_instructions: String::new(),
            no_agent_credits: false,
            strip_agent_credits: false,
            suggest_next_prompt: true,
            text_generators: BTreeMap::new(),
            dismissed_connector_sign_ins: vec![],
            idle_compaction: true,
            auto_compact_tokens: super::token_savings::SizeCompaction::DEFAULT_TOKENS,
            open_code_server: true,
            browser_sign_in_policy: "ask".into(),
        }
    }
}

pub fn standard_worktree_root() -> String {
    crate::paths::dot_nook().join("worktrees").to_string_lossy().into_owned()
}

fn clean_project_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() > 1 {
        trimmed.trim_end_matches(['/', '\\']).to_string()
    } else {
        trimmed.to_string()
    }
}

impl WorkspaceSettings {
    pub fn file() -> PathBuf {
        crate::paths::support_directory().join("workspace-settings.json")
    }

    pub fn load_from(file: &std::path::Path) -> Self {
        let settings: Self = std::fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        super::models::set_branch_prefix(&settings.branch_prefix);
        super::traffic::set_enabled(settings.keep_traffic);
        super::model_manifest::set_online(settings.online_model_list);
        super::capacity::set_max_working_sessions(settings.max_working_sessions);
        super::token_savings::set_idle_compaction_enabled(settings.idle_compaction);
        super::token_savings::set_auto_compact_tokens(settings.auto_compact_tokens);
        super::token_savings::set_omit_agent_credits(settings.no_agent_credits);
        settings
    }

    pub fn save_to(&self, file: &std::path::Path) {
        super::models::set_branch_prefix(&self.branch_prefix);
        super::traffic::set_enabled(self.keep_traffic);
        super::model_manifest::set_online(self.online_model_list);
        super::capacity::set_max_working_sessions(self.max_working_sessions);
        super::token_savings::set_idle_compaction_enabled(self.idle_compaction);
        super::token_savings::set_auto_compact_tokens(self.auto_compact_tokens);
        super::token_savings::set_omit_agent_credits(self.no_agent_credits);
        if let Ok(bytes) = serde_json::to_vec_pretty(self) {
            let _ = crate::paths::write_atomic(file, &bytes);
        }
    }

    pub fn worktree_root(&self) -> String {
        if self.worktree_root.trim().is_empty() {
            standard_worktree_root()
        } else {
            self.worktree_root.clone()
        }
    }

    pub fn remember_project(&mut self, path: &str) {
        let clean = clean_project_path(path);
        if clean.is_empty() {
            return;
        }
        self.last_project = clean.clone();
        self.recent_projects.retain(|p| clean_project_path(p) != clean);
        self.recent_projects.insert(0, clean);
        self.recent_projects.truncate(12);
    }

    /// Keeps what `config` chose for its folder. `permission` is the one you chose: a plan runs with a safer one.
    pub fn remember_folder_choices(&mut self, config: &NewRunConfig, permission: PermissionPolicy) {
        let path = clean_project_path(&config.project_path);
        if path.is_empty() {
            return;
        }
        let mut agents = self.folder_choices.remove(&path).map(|c| c.agents).unwrap_or_default();
        agents.insert(
            config.provider.id().into(),
            FolderAgentChoice {
                profile_id: config.profile_id.clone(),
                model: config.model.clone(),
                effort: config.effort.clone().filter(|e| !e.is_empty()),
            },
        );
        self.folder_choices
            .insert(path, FolderChoices { provider: config.provider, mode: config.mode, permission, isolation: config.isolation, agents });
    }

    /// What `path` sets for itself (empty when nothing).
    pub fn project(&self, path: &str) -> ProjectOverride {
        self.project_overrides.get(&clean_project_path(path)).cloned().unwrap_or_default()
    }

    /// Sets what `path` sets for itself; an override with nothing in it is removed.
    pub fn set_project(&mut self, path: &str, mut value: ProjectOverride) {
        let key = clean_project_path(path);
        if key.is_empty() {
            return;
        }
        value.name = value.name.filter(|n| !n.trim().is_empty());
        value.branch_prefix = value.branch_prefix.filter(|p| !p.trim().is_empty()).map(|p| super::models::normalized_branch_prefix(&p));
        value.browser_sign_ins = value.browser_sign_ins.as_deref().and_then(normalize_browser_sign_in_policy);
        value.submodules = value.submodules.filter(|s| matches!(s.as_str(), "recursive" | "topLevel" | "skip"));
        value.icon = value.icon.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
        value.agents_off.retain(|a| !a.trim().is_empty());
        value.agents_off.sort();
        value.agents_off.dedup();
        if value.is_empty() {
            self.project_overrides.remove(&key);
        } else {
            self.project_overrides.insert(key, value);
        }
    }

    pub fn is_archived_project(&self, path: &str) -> bool {
        self.project(path).archived
    }

    /// Whether automatic worktree cleanup rules apply to `path` (enabled by default unless overridden to `false`).
    pub fn worktree_cleanup_enabled(&self, path: &str) -> bool {
        self.project(path).worktree_cleanup.unwrap_or(true)
    }

    /// Whether auto-pull is enabled for `path`, falling back to the global setting when inherited.
    pub fn auto_pull_enabled(&self, path: &str, global_auto_pull: bool) -> bool {
        self.project(path).auto_pull.unwrap_or(global_auto_pull)
    }

    /// The values a new session in `path` starts with, falling back to default `WorktreeSettings` for global source-control flags.
    pub fn defaults_for(&self, path: &str) -> ProjectDefaults {
        self.defaults_for_with_worktrees(path, &crate::settings::WorktreeSettings::default())
    }

    /// The values a new session in `path` starts with: the project's own where it sets them, else the ones for all.
    pub fn defaults_for_with_worktrees(&self, path: &str, worktrees: &crate::settings::WorktreeSettings) -> ProjectDefaults {
        let o = self.project(path);
        let mut own = vec![];
        let mut pick = |set: bool, name: &'static str| {
            if set {
                own.push(name);
            }
        };
        let normalized_browser_sign_ins = o.browser_sign_ins.as_deref().and_then(normalize_browser_sign_in_policy);
        pick(o.provider.is_some(), "provider");
        pick(o.mode.is_some(), "mode");
        pick(o.permission.is_some(), "permission");
        pick(o.isolation.is_some(), "isolation");
        pick(o.branch_prefix.is_some(), "branchPrefix");
        pick(o.worktree_cleanup.is_some(), "worktreeCleanup");
        pick(normalized_browser_sign_ins.is_some(), "browserSignIns");
        pick(o.title_instructions.is_some(), "titleInstructions");
        pick(o.agent_instructions.is_some(), "agentInstructions");
        pick(o.auto_pull.is_some(), "autoPull");
        pick(o.submodules.is_some(), "submodules");
        let global_browser_sign_ins = normalize_browser_sign_in_policy(&self.browser_sign_in_policy).unwrap_or_else(|| "ask".into());
        ProjectDefaults {
            provider: o.provider.unwrap_or(self.default_provider),
            mode: o.mode.unwrap_or(self.default_mode),
            permission: o.permission.unwrap_or(self.default_permission),
            isolation: o.isolation.unwrap_or(self.default_isolation),
            branch_prefix: super::models::normalized_branch_prefix(o.branch_prefix.as_deref().unwrap_or(&self.branch_prefix)),
            worktree_cleanup: o.worktree_cleanup.unwrap_or(true),
            browser_sign_ins: normalized_browser_sign_ins.unwrap_or(global_browser_sign_ins),
            title_instructions: o.title_instructions.unwrap_or_default(),
            agent_instructions: o.agent_instructions.unwrap_or_else(|| self.agent_instructions.clone()),
            auto_pull: o.auto_pull.unwrap_or(worktrees.auto_pull_default_branch),
            submodules: o.submodules.unwrap_or_else(|| worktrees.submodules.clone()),
            agents_off: o.agents_off,
            icon: o.icon,
            own,
        }
    }

    pub fn forget_project(&mut self, path: &str) {
        let clean = clean_project_path(path);
        if clean.is_empty() {
            return;
        }
        self.folder_choices.remove(&clean);
        self.recent_projects.retain(|p| clean_project_path(p) != clean);
        self.favorite_projects.retain(|p| clean_project_path(p) != clean);
        if clean_project_path(&self.last_project) == clean {
            self.last_project.clear();
        }
    }

    /// "Locate folder…": a project folder moved from `old` to `new`. Its place among favorites and recent projects,
    /// the last project, folder choices, and per-project overrides follow it, as do folders inside it. What the new
    /// place already set for itself wins over what moves along.
    pub fn relink_project(&mut self, old: &str, new: &str) {
        use super::session_relocation;
        self.favorite_projects = session_relocation::rebased_list(&self.favorite_projects, old, new);
        self.recent_projects = session_relocation::rebased_list(&self.recent_projects, old, new);
        if let Some(last) = session_relocation::rebased(&self.last_project, old, new) {
            self.last_project = last;
        }
        let moved_choices: Vec<(String, String)> =
            self.folder_choices.keys().filter_map(|k| session_relocation::rebased(k, old, new).map(|m| (k.clone(), m))).collect();
        for (from, to) in moved_choices {
            if let Some(choices) = self.folder_choices.remove(&from) {
                self.folder_choices.entry(to).or_insert(choices);
            }
        }
        let moved_overrides: Vec<(String, String)> =
            self.project_overrides.keys().filter_map(|k| session_relocation::rebased(k, old, new).map(|m| (k.clone(), m))).collect();
        for (from, to) in moved_overrides {
            if let Some(incoming) = self.project_overrides.remove(&from) {
                match self.project_overrides.get_mut(&to) {
                    Some(existing) => existing.merge_from(incoming),
                    None => {
                        self.project_overrides.insert(to, incoming);
                    }
                }
            }
        }
    }

    /// Known project folders a session can move to: favorites, recent projects, and projects with saved overrides,
    /// without `current` and without archived projects.
    pub fn move_targets(&self, current: &str) -> Vec<String> {
        let mut known = Vec::with_capacity(self.favorite_projects.len() + self.recent_projects.len() + self.project_overrides.len());
        known.extend(self.favorite_projects.iter().cloned());
        known.extend(self.recent_projects.iter().cloned());
        known.extend(self.project_overrides.keys().cloned());
        super::session_relocation::targets(&known, current).into_iter().filter(|p| !self.is_archived_project(p)).collect()
    }

    pub fn toggle_favorite_project(&mut self, path: &str) {
        let clean = clean_project_path(path);
        if clean.is_empty() {
            return;
        }
        let mut next = Vec::with_capacity(self.favorite_projects.len() + 1);
        let mut removed = false;
        for existing in &self.favorite_projects {
            let item = clean_project_path(existing);
            if item.is_empty() {
                continue;
            }
            if item == clean {
                removed = true;
            } else if !next.contains(&item) {
                next.push(item);
            }
        }
        if !removed {
            next.push(clean);
        }
        self.favorite_projects = next;
    }

    pub fn model(&self, provider: RunProvider) -> String {
        self.default_models.get(provider.id()).cloned().unwrap_or_default()
    }

    /// Een veilige standaard die de agent echt ondersteunt.
    pub fn permission(&self, provider: RunProvider) -> PermissionPolicy {
        if provider.capabilities().policies.contains(&self.default_permission) {
            self.default_permission
        } else {
            PermissionPolicy::AcceptEdits
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recent_projects_and_defaults() {
        let mut s = WorkspaceSettings::default();
        assert_eq!(s.default_isolation, IsolationMode::Worktree);
        assert!(s.agent_tools);
        for i in 0..15 {
            s.remember_project(&format!("/p{i}"));
        }
        s.remember_project("/p3");
        assert_eq!(s.recent_projects.len(), 12);
        assert_eq!(s.recent_projects[0], "/p3");
        assert_eq!(s.last_project, "/p3");
        s.toggle_favorite_project("/p3/");
        s.toggle_favorite_project("/p5");
        assert_eq!(s.favorite_projects, vec!["/p3", "/p5"]);
        s.toggle_favorite_project("/p5/");
        assert_eq!(s.favorite_projects, vec!["/p3"]);
        s.forget_project("/p3/");
        assert!(s.last_project.is_empty());
        assert!(s.favorite_projects.is_empty());
        assert!(!s.recent_projects.contains(&"/p3".to_string()));
        let back: WorkspaceSettings = serde_json::from_str(r#"{"showCost":false,"unknown":1}"#).unwrap();
        assert!(!back.show_cost);
        assert!(back.default_efforts.is_empty() && back.default_profiles.is_empty(), "old files still load");
        assert!(back.worktree_root().ends_with("worktrees"));
        assert!(back.folder_choices.is_empty(), "old files still load");
        assert_eq!(back.timeline_detail, "everything", "an old file shows every step");
        assert_eq!(back.screen_reader_announcements, "replies", "as on the Mac, replies by default");
    }

    #[test]
    fn folder_choices_stay_per_folder_and_per_agent() {
        let mut s = WorkspaceSettings::default();
        let mut config = NewRunConfig {
            provider: RunProvider::Claude,
            profile_id: "work".into(),
            model: "opus".into(),
            effort: Some("high".into()),
            project_path: "/app/".into(),
            ..Default::default()
        };
        s.remember_folder_choices(&config, PermissionPolicy::AcceptEdits);
        config.provider = RunProvider::Codex;
        config.model = "gpt".into();
        config.effort = None;
        s.remember_folder_choices(&config, PermissionPolicy::AcceptEdits);

        let app = &s.folder_choices["/app"];
        assert_eq!(app.provider, RunProvider::Codex);
        assert_eq!(app.agents["claude"].model, "opus", "the other agent's choices stay");
        assert_eq!(app.agents["codex"].effort, None);
        assert_eq!(s.folder_choices.len(), 1);

        let json = serde_json::to_string(&s).unwrap();
        let back: WorkspaceSettings = serde_json::from_str(&json).unwrap();
        assert_eq!(back.folder_choices, s.folder_choices);

        s.forget_project("/app");
        assert!(s.folder_choices.is_empty());
    }

    #[test]
    fn project_cleanup_and_browser_sign_ins_overrides() {
        let mut s = WorkspaceSettings::default();
        assert!(s.worktree_cleanup_enabled("/repo"));
        let base = s.defaults_for("/repo");
        assert!(base.worktree_cleanup);
        assert_eq!(base.browser_sign_ins, "ask");
        assert!(!base.own.contains(&"worktreeCleanup"));
        assert!(!base.own.contains(&"browserSignIns"));

        // Per-project overrides normalize macOS aliases ("on"/"off") and disable cleanup only for that project.
        s.set_project(
            "/repo/",
            ProjectOverride { worktree_cleanup: Some(false), browser_sign_ins: Some("on".into()), ..Default::default() },
        );
        assert!(!s.worktree_cleanup_enabled("/repo"));
        assert!(s.worktree_cleanup_enabled("/other"));
        let overridden = s.defaults_for("/repo");
        assert!(!overridden.worktree_cleanup);
        assert_eq!(overridden.browser_sign_ins, "keep");
        assert!(overridden.own.contains(&"worktreeCleanup"));
        assert!(overridden.own.contains(&"browserSignIns"));

        // Invalid browser policy values are ignored and fall back to global policy.
        s.browser_sign_in_policy = "off".into();
        s.set_project("/repo", ProjectOverride { browser_sign_ins: Some("maybe".into()), ..Default::default() });
        assert!(s.project_overrides.is_empty(), "empty override after normalization is pruned");
        let inherited = s.defaults_for("/repo");
        assert!(inherited.worktree_cleanup);
        assert_eq!(inherited.browser_sign_ins, "forget");
        assert!(!inherited.own.contains(&"browserSignIns"));
    }

    #[test]
    fn relink_project_follows_folder_and_preserves_destination_overrides() {
        let mut s = WorkspaceSettings {
            favorite_projects: vec!["/code/app".into(), "/work/app".into(), "/other".into()],
            recent_projects: vec!["/code/app".into(), "/code/app/web".into(), "/other".into()],
            last_project: "/code/app".into(),
            ..Default::default()
        };
        s.set_project("/code/app", ProjectOverride { name: Some("App".into()), icon: Some("a".into()), ..Default::default() });
        s.set_project("/code/app/web", ProjectOverride { name: Some("Web".into()), ..Default::default() });
        s.set_project("/work/app", ProjectOverride { icon: Some("mine".into()), ..Default::default() });
        s.set_project("/other", ProjectOverride { name: Some("Other".into()), ..Default::default() });

        s.relink_project("/code/app", "/work/app");

        assert_eq!(s.favorite_projects, vec!["/work/app", "/other"]);
        assert_eq!(s.recent_projects, vec!["/work/app", "/work/app/web", "/other"]);
        assert_eq!(s.last_project, "/work/app");
        assert!(!s.project_overrides.contains_key("/code/app"));
        let merged = s.project("/work/app");
        assert_eq!(merged.name.as_deref(), Some("App"));
        assert_eq!(merged.icon.as_deref(), Some("mine"), "destination override wins");
        assert_eq!(s.project("/work/app/web").name.as_deref(), Some("Web"));
        assert_eq!(s.project("/other").name.as_deref(), Some("Other"));
    }

    #[test]
    fn move_targets_excludes_current_and_archived_projects() {
        let mut s = WorkspaceSettings {
            favorite_projects: vec!["/a".into(), "/archived".into()],
            recent_projects: vec!["/b".into(), "/a".into(), "/current".into()],
            ..Default::default()
        };
        s.set_project("/archived", ProjectOverride { archived: true, ..Default::default() });
        s.set_project("/override-only", ProjectOverride { name: Some("Custom".into()), ..Default::default() });

        assert_eq!(s.move_targets("/current/"), vec!["/a", "/b", "/override-only"]);
    }
}
