//! Start en volgt coding-agents in de werkruimte (`WorkspaceManager` op de Mac). De interface praat alleen met dit
//! object. Eén proces per beurt: een vervolgbericht gaat verder met `--resume` (Claude Code), `exec resume` (Codex) of
//! `--resume` (Gemini CLI). Zo blijven er geen losse processen hangen, en verdergaan na een herstart van Nook werkt
//! precies hetzelfde.
//!
//! Alles wat de interface moet weten, gaat via [`ManagerEvent`]. De status staat achter één mutex die nooit over een
//! `await` vastgehouden wordt.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;
use uuid::Uuid;

use super::bridge::BridgeLaunch;
use super::command::{self, CommandInput};
use super::driver;
use super::git::{self, Git, GitStatus, Worktree};
use super::limits;
use super::models::*;
use super::parsers::{self, ClaudeEvent, CodexEvent, GeminiEvent, TokenCounts};
use super::paths::{self, Verdict};
use super::project_script_trust::{self, ProjectScriptApprovals, ProjectScriptRequest, ProjectScriptTrust, ScriptApprovalPurpose};
use super::queue::MessageQueue;
use super::rollback::{self, ConversationLog, ConversationMark, Plan};
use super::store::{RunStore, UsageFilter, UsageReport, EVENT_LIMIT};
use super::terminal::{self, ProjectScript};
use super::worktree_setup::{SetupStep, WorktreeSetupProgress, REMOTE_BASE_REFRESH_TTL, START_FETCH_TIMEOUT};
use crate::agents::models::{
    approval_title, AgentApproval, ApprovalDecision, ApprovalOrigin, QuestionItem, QuestionOption, QuestionRequest,
};
use crate::agents::risk::{self, RiskLevel};
use crate::i18n::{tr, trf};
use crate::services::recap::RecapSink;

/// Een toestemmingsvraag van een sessie die Nook draait.
#[derive(Debug, Clone, PartialEq)]
pub struct PendingPermission {
    pub id: String,
    pub run_id: Uuid,
    pub tool: String,
    pub summary: String,
    pub input: Value,
    pub suggestions: Option<Value>,
    pub event_id: Uuid,
    pub created: DateTime<Utc>,
}

impl PendingPermission {
    pub fn can_always(&self) -> bool {
        self.suggestions.as_ref().and_then(Value::as_array).is_some_and(|a| !a.is_empty())
    }
}

/// Een vraag van een agent in een sessie die Nook draait (AskUserQuestion van Claude Code).
#[derive(Debug, Clone, PartialEq)]
pub struct PendingQuestion {
    pub id: String,
    pub run_id: Uuid,
    pub items: Vec<QuestionItem>,
    pub input: Value,
    pub created: DateTime<Utc>,
    /// Asked before Nook restarted: nothing waits for it any more, so the answer goes to the agent as a message.
    pub restored: bool,
}

/// De laatste git-stand die Nook voor een sessie zag.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitSnapshot {
    pub status: Option<GitStatus>,
    pub ahead: Option<u32>,
    pub behind: Option<u32>,
    pub error: Option<String>,
    pub loading: bool,
    /// True when the local session's working folder no longer exists on disk (moved or renamed, AG-145).
    #[serde(default)]
    pub folder_gone: bool,
}

/// Eén rij in het overzicht van worktrees.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeRow {
    pub repo_root: String,
    pub worktree: Worktree,
    pub run_ids: Vec<Uuid>,
    pub changed_files: Option<usize>,
    pub ahead: Option<u32>,
    pub behind: Option<u32>,
    pub base_branch: Option<String>,
}

/// Wat de map van een project is, voor "Nieuwe sessie".
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectInfo {
    pub path: String,
    pub name: String,
    pub verdict: Verdict,
    pub verdict_message: String,
    pub repo_root: Option<String>,
    pub current_branch: Option<String>,
    pub branches: Vec<String>,
    pub default_base: Option<String>,
    pub has_commits: bool,
    pub dirty_files: usize,
    pub is_worktree: bool,
}

#[derive(Debug, Clone)]
#[allow(clippy::large_enum_variant)]
pub enum ManagerEvent {
    /// De lijst sessies of hun stand veranderde.
    Changed,
    /// De tijdlijn van deze sessie veranderde.
    Timeline(Uuid),
    Approval(AgentApproval),
    ApprovalGone(String),
    Question(QuestionRequest),
    QuestionGone(String),
    /// Een beurt is klaar (of mislukt, of gestopt), met het laatste antwoord van de agent.
    TurnFinished(WorkspaceRun, String),
}

/// De omgeving voor een account (profiel-id), zoals `CLAUDE_CONFIG_DIR` of een API-sleutel.
pub type AccountEnvironment = Box<dyn Fn(&str) -> BTreeMap<String, String> + Send + Sync>;

/// Wat de app aan de manager geeft: waar de agents staan, de omgeving per account, de brug.
pub struct Hooks {
    pub executable: Box<dyn Fn(RunProvider) -> Option<String> + Send + Sync>,
    pub account_environment: AccountEnvironment,
    pub bridge: Box<dyn Fn() -> Option<BridgeLaunch> + Send + Sync>,
    /// Waar nieuwe worktrees komen (`~/.nook/worktrees`).
    pub worktree_root: Box<dyn Fn() -> String + Send + Sync>,
    /// "Hervat bij reset" staat standaard aan voor sessies die op een gebruikslimiet stopten.
    pub auto_resume_limited: Box<dyn Fn() -> bool + Send + Sync>,
}

enum Input {
    Line(String),
    Close,
}

struct Proc {
    generation: u64,
    pid: Option<u32>,
    input: Option<mpsc::UnboundedSender<Input>>,
    kill: Option<tokio::sync::oneshot::Sender<()>>,
    /// Codex app-server or ACP: the conversation over JSON-RPC (`driver::Driver`). `None` for a stream or one-shot agent.
    driver: Option<Box<dyn driver::Driver>>,
}

#[derive(Default)]
struct TurnState {
    live_text: Option<Uuid>,
    tool_events: HashMap<String, Uuid>,
    tool_names: HashMap<String, String>,
    tool_inputs: HashMap<String, Value>,
    message_usage: HashMap<String, TokenCounts>,
    last_context: Option<u64>,
    finished: bool,
    stopping: bool,
    last_error: Option<String>,
    started: Option<DateTime<Utc>>,
    live_thinking: Option<Uuid>,
    thinking_open: bool,
    streamed_thinking: Vec<Option<Uuid>>,
    steered: bool,
    steered_usage: Vec<TurnUsage>,
    /// Geblokkeerde limietvensters uit `rate_limit_event`, en wanneer elk vrijkomt.
    limit_windows: BTreeMap<String, Option<DateTime<Utc>>>,
    /// When the latest Claude request started (`PromptCache` / AG-32).
    last_request_at: Option<DateTime<Utc>>,
    /// Cache lifetime reported during this turn in seconds (`PromptCache` / AG-32).
    cache_ttl: Option<f64>,
    /// True when the turn ran a compaction (`PromptCache` / `SizeCompaction` / AG-32).
    compacted: bool,
}

/// A session a search found (`Manager::search`).
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchHit {
    pub run_id: Uuid,
    /// The words around the first match in the conversation; empty when the title matched.
    pub snippet: String,
    pub archived: bool,
}

/// About forty characters on either side of the first place `needle` (lower case) is in `text`, on one line.
pub fn snippet(text: &str, needle: &str) -> Option<String> {
    let lower = text.to_lowercase();
    let at = lower.find(needle)?;
    // Lower-casing can change byte lengths; fall back to the start when the offset is not a boundary in `text`.
    let chars: Vec<char> = text.chars().collect();
    let start_char = lower[..at].chars().count();
    let from = start_char.saturating_sub(40);
    let to = (start_char + needle.chars().count() + 40).min(chars.len());
    let mut out: String = chars[from..to].iter().collect::<String>().split_whitespace().collect::<Vec<_>>().join(" ");
    if from > 0 {
        out.insert(0, '…');
    }
    if to < chars.len() {
        out.push('…');
    }
    Some(out)
}

#[derive(Default)]
struct Inner {
    runs: Vec<WorkspaceRun>,
    events: HashMap<Uuid, Vec<RunEvent>>,
    approvals: HashMap<Uuid, Vec<PendingPermission>>,
    questions: HashMap<Uuid, Vec<PendingQuestion>>,
    queues: BTreeMap<Uuid, MessageQueue>,
    processes: HashMap<Uuid, Proc>,
    turns: HashMap<Uuid, TurnState>,
    git: HashMap<Uuid, GitSnapshot>,
    worktrees: Vec<WorktreeRow>,
    fork_next: HashSet<Uuid>,
    /// Sessions whose failed turn is being tried again in a new conversation (`recoveringConversation`): a second
    /// failure is told as it is.
    recovering: HashSet<Uuid>,
    generation: u64,
    dirty_runs: bool,
    dirty_events: HashSet<Uuid>,
    dirty_queues: bool,
    /// Nook is quitting: no turn starts any more.
    quitting: bool,
    /// `continue_interrupted` ran this launch.
    continued_after_launch: bool,
    /// Beurten die op een gebruikslimiet stopten, met de reset als die bekend is.
    limited: HashMap<Uuid, Option<DateTime<Utc>>>,
    /// Het lopende "hervat bij reset" per sessie (een teller, zodat een oud wachten niets meer doet).
    limit_resumes: HashMap<Uuid, u64>,
    /// The `/` commands each session's agent announced (ACP), kept while Nook runs.
    commands: HashMap<Uuid, Vec<driver::SlashCommand>>,
    /// FIFO queue of turns waiting for a free concurrency slot (`CapacityScheduler` on macOS, AG-75).
    capacity: super::capacity::CapacityScheduler,
    /// Live worktree setup checklist progress per session (in memory only, AG-94).
    worktree_setups: HashMap<Uuid, WorktreeSetupProgress>,
    /// In-flight background worktree preparation task handles, aborted when stopped or deleted (AG-94).
    prepare_tasks: HashMap<Uuid, tokio::task::AbortHandle>,
    /// Last `git fetch` time per normalized `(repo_root, base_branch)` key so fetches happen at most once per 2 minutes.
    remote_base_refreshed: HashMap<String, DateTime<Utc>>,
    /// MCP connectors each session's agent reported as needing sign-in (`connectorSignIns` on the Mac, AG-31).
    connector_sign_ins: HashMap<Uuid, Vec<super::connector_sign_in::ConnectorSignIn>>,
    /// Active sign-in status polling tasks per `(run_id, server_name)`.
    connector_checks: HashMap<Uuid, HashMap<String, tokio::task::AbortHandle>>,
    /// Pending replies to control requests sent over a live running agent process, keyed by `request_id`.
    control_replies: HashMap<String, ControlReplySender>,
    /// Untrusted context notes set by MCP apps for each session's next turn (`mcpAppContexts` on the Mac).
    pub(super) mcp_app_contexts: HashMap<Uuid, BTreeMap<String, String>>,
    /// Sessions currently running an automatic idle/size `/compact` turn (`idleCompacting` on macOS, AG-32).
    idle_compacting: HashSet<Uuid>,
    /// Shared `opencode serve` hosts keyed by `executable|profile_id` (`openCodeHosts`, AG-22).
    opencode_hosts: HashMap<String, Arc<super::opencode_server::OpenCodeServerHost>>,
    /// Per-session links to a shared `opencode serve` host (`openCodeLinks`, AG-22).
    opencode_links: HashMap<Uuid, super::opencode_server::OpenCodeLink>,
    /// Pending OpenCode permission requests keyed by `oc-<id>`.
    opencode_requests: HashMap<String, (Uuid, super::opencode_protocol::OpenCodePermission)>,
    /// Pending OpenCode forms (questions) keyed by `ocform-<id>`.
    opencode_forms: HashMap<String, (Uuid, super::opencode_protocol::OpenCodeForm)>,
    /// Executables whose `opencode serve` is unsupported or failed to start; fall back to ACP until restart.
    opencode_fallback: HashSet<String>,
    /// Prompts waiting while a session's `opencode serve` host or session is opening.
    opencode_warm_prompts: HashMap<Uuid, String>,
    /// Idle-close timers for OpenCode server sessions.
    opencode_idle_close: HashMap<Uuid, tokio::task::AbortHandle>,
    /// Grace-period stop timers for idle OpenCode server hosts.
    opencode_host_stops: HashMap<String, tokio::task::AbortHandle>,
    /// `$HOME` per remote machine where Nook's MCP server (`nook-mcp`) has been installed in this run.
    pub(super) remote_homes: HashMap<String, String>,
    /// Per-session token proving that an incoming remote bridge connection belongs to that session.
    pub(super) bridge_tokens: HashMap<Uuid, String>,
}

type ControlReplySender = tokio::sync::oneshot::Sender<(Option<Value>, Option<String>)>;

impl Inner {
    /// Whether `id` currently has an active turn driver (either a child process or an OpenCode server turn).
    fn has_active_driver(&self, id: Uuid) -> bool {
        self.processes.contains_key(&id)
            || self.opencode_warm_prompts.contains_key(&id)
            || (self.opencode_links.contains_key(&id) && self.turns.contains_key(&id))
    }
}

#[path = "opencode_driver.rs"]
mod opencode_driver;

type Notify = Box<dyn Fn(ManagerEvent) + Send + Sync>;
type TelemetryProvider = Arc<dyn Fn() -> crate::services::telemetry::OtlpConfig + Send + Sync>;
/// Opens a terminal in `folder` running `command` with tab title `title`, returning a closure that reports whether
/// the terminal is still running (`runScript` on macOS, AG-94).
pub type ScriptRunner = Arc<dyn Fn(&str, &str, &str) -> Option<Box<dyn Fn() -> bool + Send + Sync>> + Send + Sync>;

/// Resolves a per-account executable override (`accountExecutable` on the Mac, CH-98).
pub type AccountExecutable = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;
/// Resolves extra arguments appended to every launch under an account (`accountArguments` on the Mac, CH-98).
pub type AccountArguments = Arc<dyn Fn(&str) -> Vec<String> + Send + Sync>;
/// Runs right before an agent process is interrupted or terminated so paused child commands can receive the signal (`AgentGovernor`, AG-76).
pub type BeforeStop = Arc<dyn Fn(u32) + Send + Sync>;
/// Reports whether OpenCode should run through `opencode serve` (`ws.openCodeServer`, AG-22).
pub type OpenCodeServerEnabled = Arc<dyn Fn() -> bool + Send + Sync>;

pub struct Manager {
    inner: Mutex<Inner>,
    store: RunStore,
    notify: Notify,
    hooks: Hooks,
    git: Option<Git>,
    runtime: tokio::runtime::Handle,
    /// Het weekoverzicht: prompts, tools, beslissingen en beurten.
    pub recap: RecapSink,
    /// Optional resolver for active OTLP telemetry config (AG-33 / SV-05); falls back to settings + process env.
    telemetry_provider: Mutex<Option<TelemetryProvider>>,
    /// Optional runner that opens a visible terminal for `nook.json` `runOnWorktreeCreate` scripts (AG-94).
    script_runner: Mutex<Option<ScriptRunner>>,
    /// Optional per-account executable override (`accountExecutable` on the Mac, CH-98).
    account_executable: Mutex<Option<AccountExecutable>>,
    /// Optional per-account extra arguments (`accountArguments` on the Mac, CH-98).
    account_arguments: Mutex<Option<AccountArguments>>,
    /// Optional callback fired right before interrupting an agent PID (`AgentGovernor`, AG-76).
    before_stop: Mutex<Option<BeforeStop>>,
    /// Optional predicate for `ws.openCodeServer` (defaults to `true`, AG-22).
    open_code_server: Mutex<Option<OpenCodeServerEnabled>>,
    /// Persistent trust list of allowed `nook.json` commands per project (AG-149).
    script_trust: Arc<ProjectScriptTrust>,
    /// Live queue of pending `nook.json` command approval requests (AG-149).
    script_approvals: Arc<ProjectScriptApprovals>,
}

#[path = "manager_remote.rs"]
mod remote_start;

/// Verzamelt events en stuurt ze pas als de mutex los is.
#[derive(Default)]
struct Out(Vec<ManagerEvent>);

impl Out {
    fn push(&mut self, e: ManagerEvent) {
        self.0.push(e);
    }
}

impl Manager {
    pub fn new(
        directory: std::path::PathBuf,
        hooks: Hooks,
        runtime: tokio::runtime::Handle,
        notify: impl Fn(ManagerEvent) + Send + Sync + 'static,
    ) -> Arc<Self> {
        let trust_file = directory.join("trusted-project-commands.json");
        let script_trust = Arc::new(ProjectScriptTrust::load_from(trust_file));
        let script_approvals = Arc::new(ProjectScriptApprovals::new(Arc::clone(&script_trust)));
        let store = RunStore::new(directory);
        let mut inner = Inner { runs: store.load_runs(Utc::now()), queues: store.load_queues(), ..Default::default() };
        inner.dirty_runs = inner.runs.iter().any(|r| r.status_detail.as_deref() == Some("interrupted"));
        let manager = Arc::new(Self {
            inner: Mutex::new(inner),
            store,
            notify: Box::new(notify),
            hooks,
            git: Git::locate(),
            runtime,
            recap: RecapSink::default(),
            telemetry_provider: Mutex::new(None),
            script_runner: Mutex::new(None),
            account_executable: Mutex::new(None),
            account_arguments: Mutex::new(None),
            before_stop: Mutex::new(None),
            open_code_server: Mutex::new(None),
            script_trust,
            script_approvals,
        });
        let notify_mgr = Arc::downgrade(&manager);
        manager.script_approvals.set_on_change(move || {
            if let Some(m) = notify_mgr.upgrade() {
                m.emit(Out(vec![ManagerEvent::Changed]));
            }
        });
        manager.restore_waiting();
        // Na een herstart: wat op de reset van een limiet wachtte, wacht weer.
        let waiting: Vec<Uuid> = manager.runs().iter().filter(|r| r.auto_resume && r.limit_reset_at.is_some()).map(|r| r.id).collect();
        for id in waiting {
            manager.arm_limit_resume(id);
        }
        manager
    }

    /// Persistent trust list of allowed `nook.json` commands per project (AG-149).
    pub fn script_trust(&self) -> &Arc<ProjectScriptTrust> {
        &self.script_trust
    }

    /// Live queue of pending `nook.json` script approval requests (AG-149).
    pub fn script_approvals(&self) -> &Arc<ProjectScriptApprovals> {
        &self.script_approvals
    }

    /// Pending `nook.json` script approval requests awaiting user decision (AG-149).
    pub fn pending_script_approvals(&self) -> Vec<ProjectScriptRequest> {
        self.script_approvals.pending()
    }

    /// Registers a callback invoked right before an agent process is interrupted (`AgentGovernor`, AG-76).
    pub fn set_before_stop(&self, f: impl Fn(u32) + Send + Sync + 'static) {
        *self.before_stop.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(f));
    }

    /// Registers whether OpenCode 2.0.18+ should use its own `opencode serve` server (`ws.openCodeServer`, AG-22).
    pub fn set_open_code_server(&self, enabled: impl Fn() -> bool + Send + Sync + 'static) {
        *self.open_code_server.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(enabled));
    }

    fn open_code_server_enabled(&self) -> bool {
        self.open_code_server.lock().unwrap_or_else(|e| e.into_inner()).clone().is_none_or(|f| f())
    }

    fn notify_before_stop(&self, pid: Option<u32>) {
        if let Some(pid) = pid {
            if let Some(cb) = self.before_stop.lock().unwrap_or_else(|e| e.into_inner()).clone() {
                cb(pid);
            }
        }
    }

    /// Currently running agent processes with their session ID, OS PID, and turn start time (`AgentGovernor`, AG-76).
    pub fn running_agents(&self) -> Vec<(Uuid, u32, DateTime<Utc>)> {
        let s = self.lock();
        let mut out: Vec<(Uuid, u32, DateTime<Utc>)> = s
            .processes
            .iter()
            .filter_map(|(&id, proc_)| {
                let pid = proc_.pid?;
                let started = s
                    .turns
                    .get(&id)
                    .and_then(|t| t.started)
                    .or_else(|| s.runs.iter().find(|r| r.id == id).map(|r| r.updated_at))
                    .unwrap_or_else(Utc::now);
                Some((id, pid, started))
            })
            .collect();
        for (&id, link) in &s.opencode_links {
            if !s.turns.contains_key(&id) {
                continue;
            }
            if let Some(pid) = s.opencode_hosts.get(&link.host).and_then(|h| h.pid()) {
                let started = s
                    .turns
                    .get(&id)
                    .and_then(|t| t.started)
                    .or_else(|| s.runs.iter().find(|r| r.id == id).map(|r| r.updated_at))
                    .unwrap_or_else(Utc::now);
                out.push((id, pid, started));
            }
        }
        out
    }

    /// Registers a per-account executable override resolver (`accountExecutable` on the Mac, CH-98).
    pub fn set_account_executable(&self, resolver: impl Fn(&str) -> Option<String> + Send + Sync + 'static) {
        *self.account_executable.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(resolver));
    }

    /// Registers a per-account extra launch arguments resolver (`accountArguments` on the Mac, CH-98).
    pub fn set_account_arguments(&self, resolver: impl Fn(&str) -> Vec<String> + Send + Sync + 'static) {
        *self.account_arguments.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(resolver));
    }

    fn resolve_executable(&self, provider: RunProvider, profile_id: &str) -> Option<String> {
        if !profile_id.is_empty() {
            if let Some(resolver) = self.account_executable.lock().unwrap_or_else(|e| e.into_inner()).clone() {
                if let Some(own) = resolver(profile_id) {
                    return Some(own);
                }
            }
            if provider == RunProvider::Acp {
                if let Some(agent) = super::custom_agents::CustomAgents::agent_for(profile_id) {
                    return Some(super::custom_agents::CustomAgents::find_executable(&agent.command).unwrap_or(agent.command));
                }
            }
        }
        (self.hooks.executable)(provider)
    }

    /// Git for this session's folder: here, or for a session on another machine over ssh there
    /// (`sessionGit(for:)` on the Mac).
    pub fn git_for(&self, run: &WorkspaceRun) -> Option<Git> {
        match &run.remote {
            Some(target) => Some(Git::on(target.clone())),
            None => self.git.clone(),
        }
    }

    /// The program a turn of `run` starts: on another machine the agent's own command there, else the one found here.
    fn turn_executable(&self, run: &WorkspaceRun) -> Option<String> {
        if run.remote.is_some() {
            return Some(remote_start::remote_program(run.provider));
        }
        self.resolve_executable(run.provider, &run.profile_id)
    }

    fn resolve_account_arguments(&self, profile_id: &str) -> Vec<String> {
        if profile_id.is_empty() {
            return Vec::new();
        }
        self.account_arguments.lock().unwrap_or_else(|e| e.into_inner()).clone().map(|r| r(profile_id)).unwrap_or_default()
    }

    /// Registers the host app's terminal launcher for `runOnWorktreeCreate` project scripts (AG-94).
    pub fn set_script_runner(
        &self,
        runner: impl Fn(&str, &str, &str) -> Option<Box<dyn Fn() -> bool + Send + Sync>> + Send + Sync + 'static,
    ) {
        *self.script_runner.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(runner));
    }

    fn run_setup_script(&self, folder: &str, command: &str, title: &str) -> Option<Box<dyn Fn() -> bool + Send + Sync>> {
        let runner = self.script_runner.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
        runner(folder, command, title)
    }

    /// The worktree setup checklist currently visible for `id`, matching macOS `visibleSetup(_:)`.
    pub fn visible_setup(&self, id: Uuid) -> Option<WorktreeSetupProgress> {
        let s = self.lock();
        let run = s.runs.iter().find(|r| r.id == id)?;
        Self::visible_setup_in(&s, run)
    }

    /// All currently visible worktree setup checklists keyed by session id (sent in `workspace_overview`).
    pub fn visible_setups(&self) -> HashMap<Uuid, WorktreeSetupProgress> {
        let s = self.lock();
        let mut out = HashMap::new();
        for run in &s.runs {
            if let Some(progress) = Self::visible_setup_in(&s, run) {
                out.insert(run.id, progress);
            }
        }
        out
    }

    fn visible_setup_in(s: &Inner, run: &WorkspaceRun) -> Option<WorktreeSetupProgress> {
        let progress = s.worktree_setups.get(&run.id)?;
        if run.status.is_active() || run.status == RunStatus::Failed || run.status == RunStatus::Stopped {
            return Some(progress.clone());
        }
        None
    }

    /// Whether `base` in `root` needs a fresh `git fetch` (at most once every two minutes per repo & base).
    pub fn should_refresh_remote_base(&self, root: &str, base: &str, now: DateTime<Utc>) -> bool {
        let key = format!("{}\n{base}", paths::normalize(root));
        let mut s = self.lock();
        if let Some(&last) = s.remote_base_refreshed.get(&key) {
            let elapsed = (now - last).to_std().unwrap_or_default();
            if elapsed < REMOTE_BASE_REFRESH_TTL {
                return false;
            }
        }
        s.remote_base_refreshed.insert(key, now);
        true
    }

    fn setup_step(&self, id: Uuid, change: impl FnOnce(&mut WorktreeSetupProgress)) {
        let changed = {
            let mut s = self.lock();
            if let Some(progress) = s.worktree_setups.get_mut(&id) {
                change(progress);
                true
            } else {
                false
            }
        };
        if changed {
            self.emit(Out(vec![ManagerEvent::Changed]));
        }
    }

    /// Called when an event is appended to `id`: the agent's first real output ends `StartAgent` and clears the checklist.
    fn note_setup_event(s: &mut Inner, id: Uuid, event: &RunEvent, out: &mut Out) {
        let Some(progress) = s.worktree_setups.get_mut(&id) else { return };
        if !progress.is_running(SetupStep::StartAgent) {
            return;
        }
        match event.kind {
            EventKind::Assistant
            | EventKind::Thinking
            | EventKind::Tool
            | EventKind::FileChange
            | EventKind::Approval
            | EventKind::Result => {
                s.worktree_setups.remove(&id);
                out.push(ManagerEvent::Changed);
            }
            EventKind::Error => {
                progress.fail(SetupStep::StartAgent, event.text.clone());
                out.push(ManagerEvent::Changed);
            }
            EventKind::User | EventKind::System => {}
        }
    }

    /// Clears a finished/failed/stopped setup checklist when a later turn begins; keeps it for the initial preparing turn.
    fn drop_finished_setup(s: &mut Inner, id: Uuid) {
        let keep = s.worktree_setups.get(&id).is_some_and(|p| p.is_running(SetupStep::StartAgent))
            && s.runs.iter().find(|r| r.id == id).is_some_and(|r| r.status == RunStatus::Preparing);
        if !keep {
            s.worktree_setups.remove(&id);
        }
    }

    /// Registers a live resolver for OpenTelemetry export settings (including keychain headers from the host app).
    pub fn set_telemetry_provider(&self, provider: impl Fn() -> crate::services::telemetry::OtlpConfig + Send + Sync + 'static) {
        *self.telemetry_provider.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(provider));
    }

    pub fn has_telemetry_provider(&self) -> bool {
        self.telemetry_provider.lock().unwrap_or_else(|e| e.into_inner()).is_some()
    }

    fn resolve_telemetry(&self) -> crate::services::telemetry::OtlpConfig {
        if let Some(provider) = self.telemetry_provider.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            return provider();
        }
        if cfg!(test) {
            return crate::services::telemetry::OtlpConfig::default();
        }
        let saved = crate::settings::Settings::load_from(&crate::paths::settings_file()).telemetry;
        crate::services::telemetry::OtlpConfig::resolve_process(&saved, "")
    }

    /// Whether `id` is currently waiting in the FIFO queue for a free working session slot (AG-75).
    pub fn is_waiting_for_capacity(&self, id: Uuid) -> bool {
        self.lock().capacity.is_waiting(id)
    }

    /// Holds a turn in FIFO order when `max_working_sessions` is reached; returns `true` when queued.
    fn wait_for_capacity(&self, id: Uuid, prompt: &str, executable: &str, show_prompt: bool) -> bool {
        let limit = super::capacity::max_working_sessions();
        if limit == 0 {
            return false;
        }
        let mut out = Out::default();
        {
            let mut s = self.lock();
            if s.capacity.is_waiting(id) {
                return false;
            }
            let Some(status) = s.runs.iter().find(|r| r.id == id).map(|r| r.status) else {
                return false;
            };
            if status.is_active() && status != RunStatus::Preparing {
                return false;
            }
            let others_working = s.runs.iter().filter(|r| r.id != id && r.status.is_active() && !s.capacity.is_waiting(r.id)).count();
            if !super::capacity::must_wait(limit, others_working) {
                return false;
            }
            Self::load_timeline(&self.store, &mut s, id);
            if show_prompt {
                Self::append(&mut s, id, RunEvent::new(EventKind::User, prompt.to_string()), &mut out);
            }
            s.capacity.add(id, prompt.to_string(), executable.to_string());
            let waiting_text = trf(
                "Wacht: er werken al {limit} sessies. Deze beurt start zodra er een klaar is (Instellingen › Agents › Sessies).",
                "Waiting: {limit} sessions are already working. This turn starts as soon as one of them is done (Settings › Agents › Sessions).",
                &[("limit", &limit)],
            );
            Self::update(&mut s, id, |r| {
                r.move_to(RunStatus::Preparing, Some(waiting_text.clone()), Utc::now());
            });
            Self::append(&mut s, id, RunEvent::new(EventKind::System, waiting_text), &mut out);
            out.push(ManagerEvent::Changed);
        }
        self.emit(out);
        true
    }

    /// Starts waiting turns (oldest first) as far as `max_working_sessions` now allows.
    pub fn start_waiting_turns(self: &Arc<Self>) {
        let ready = {
            let mut s = self.lock();
            if s.capacity.is_empty() {
                return;
            }
            let existing: HashSet<Uuid> = s.runs.iter().map(|r| r.id).collect();
            s.capacity.prune(|id| existing.contains(&id));
            let working = s.runs.iter().filter(|r| r.status.is_active() && !s.capacity.is_waiting(r.id)).count();
            let limit = super::capacity::max_working_sessions();
            s.capacity.dequeue_ready(limit, working)
        };
        for (id, turn) in ready {
            self.launch_turn(id, turn.prompt, turn.executable, false);
        }
    }

    /// Cancels a turn waiting for a concurrency slot so it never starts.
    fn cancel_waiting_turn(&self, id: Uuid) -> bool {
        let mut out = Out::default();
        {
            let mut s = self.lock();
            if s.capacity.remove(id).is_none() {
                return false;
            }
            Self::update(&mut s, id, |r| {
                r.move_to(RunStatus::Stopped, None, Utc::now());
            });
            Self::append(&mut s, id, RunEvent::new(EventKind::System, tr("Gestopt.", "Stopped.")), &mut out);
            out.push(ManagerEvent::Changed);
        }
        self.emit(out);
        true
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn emit(&self, out: Out) {
        for e in out.0 {
            (self.notify)(e);
        }
    }

    pub fn git_available(&self) -> bool {
        self.git.is_some()
    }

    // MARK: Lezen

    pub fn runs(&self) -> Vec<WorkspaceRun> {
        self.lock().runs.clone()
    }

    pub fn run(&self, id: Uuid) -> Option<WorkspaceRun> {
        self.lock().runs.iter().find(|r| r.id == id).cloned()
    }

    pub fn timeline(&self, id: Uuid) -> Vec<RunEvent> {
        let mut s = self.lock();
        Self::load_timeline(&self.store, &mut s, id);
        s.events.get(&id).cloned().unwrap_or_default()
    }

    /// Every session whose title or conversation holds `query` (`TimelineSearch` across sessions, #1498), archived
    /// ones too, newest first: the run and the words around the first match. Timelines not open are read from disk
    /// without being kept.
    pub fn search(&self, query: &str, limit: usize) -> Vec<SearchHit> {
        let needle = query.trim().to_lowercase();
        if needle.chars().count() < 2 {
            return vec![];
        }
        let mut runs = self.lock().runs.clone();
        runs.sort_by_key(|b| std::cmp::Reverse(b.updated_at));
        let mut hits = vec![];
        for run in runs {
            if hits.len() >= limit {
                break;
            }
            if run.title.to_lowercase().contains(&needle) {
                hits.push(SearchHit { run_id: run.id, snippet: String::new(), archived: run.archived });
                continue;
            }
            let loaded = self.lock().events.get(&run.id).cloned();
            let events = loaded.unwrap_or_else(|| self.store.load_events(run.id));
            let found =
                events.iter().filter(|e| matches!(e.kind, EventKind::User | EventKind::Assistant)).find_map(|e| snippet(&e.text, &needle));
            if let Some(snippet) = found {
                hits.push(SearchHit { run_id: run.id, snippet, archived: run.archived });
            }
        }
        hits
    }

    fn load_timeline(store: &RunStore, s: &mut Inner, id: Uuid) {
        s.events.entry(id).or_insert_with(|| store.load_events(id));
    }

    pub fn queue(&self, id: Uuid) -> MessageQueue {
        self.lock().queues.get(&id).cloned().unwrap_or_default()
    }

    pub fn git_snapshot(&self, id: Uuid) -> Option<GitSnapshot> {
        self.lock().git.get(&id).cloned()
    }

    pub fn worktree_rows(&self) -> Vec<WorktreeRow> {
        self.lock().worktrees.clone()
    }

    pub fn is_running(&self, id: Uuid) -> bool {
        self.lock().has_active_driver(id)
    }

    pub fn usage_report(&self, filter: &UsageFilter) -> UsageReport {
        UsageReport::make(&self.runs(), filter, chrono::Local::now().date_naive())
    }

    /// Alle toestemmingsvragen van sessies, zoals de balk en de tab Agents ze tonen.
    pub fn pending_approvals(&self) -> Vec<AgentApproval> {
        let s = self.lock();
        let mut list = vec![];
        for run in &s.runs {
            for p in s.approvals.get(&run.id).into_iter().flatten() {
                list.push(Self::approval_view(run, p));
            }
        }
        list
    }

    fn approval_view(run: &WorkspaceRun, p: &PendingPermission) -> AgentApproval {
        let command = tool_summary::command(&p.input);
        let assessment = command
            .as_deref()
            .map(risk::assess)
            .unwrap_or_else(|| risk::CommandAssessment::review(tr("Lees het even na", "Read it over first")));
        let edit = crate::agents::hub::edit_diff(&p.tool, &p.input);
        let danger = assessment.level == RiskLevel::Danger;
        // An MCP tool by its readable name and server (in the title), with every argument it gets.
        let mcp = crate::agents::mcp_name::McpToolName::parse(&p.tool);
        let arguments = if mcp.is_some() { crate::agents::mcp_name::arguments(&p.input) } else { String::new() };
        let note = if mcp.is_some() && !danger { crate::agents::hub::MCP_NOTE.to_string() } else { assessment.note.clone() };
        AgentApproval {
            id: format!("run-{}", p.id),
            origin: ApprovalOrigin::Run { run_id: run.id.to_string(), request_id: p.id.clone() },
            agent_name: run.provider.display_name().into(),
            project: run.title.clone(),
            tool: p.tool.clone(),
            title: if danger { assessment.title.clone() } else { approval_title(run.provider.display_name(), &p.tool) },
            command: if arguments.is_empty() { command.unwrap_or_else(|| p.summary.clone()) } else { arguments },
            diff: edit.map(|e| e.0).unwrap_or_default(),
            note,
            danger,
            can_always: p.can_always(),
            can_terminal: false,
            session_key: format!("run:{}", run.id),
            created: p.created,
            always_scope: if p.can_always() {
                crate::agents::permission_scope::preview(&crate::agents::permission_scope::rules(p.suggestions.as_ref()))
            } else {
                None
            },
        }
    }

    /// De toestemmingsvragen van één sessie, zoals de agent ze stuurde (voor de companion).
    pub fn permissions(&self, id: Uuid) -> Vec<PendingPermission> {
        self.lock().approvals.get(&id).cloned().unwrap_or_default()
    }

    pub fn questions(&self, id: Uuid) -> Vec<PendingQuestion> {
        self.lock().questions.get(&id).cloned().unwrap_or_default()
    }

    /// Het laatste antwoord van de agent in een sessie.
    pub fn last_answer(&self, id: Uuid) -> String {
        let mut s = self.lock();
        Self::load_timeline(&self.store, &mut s, id);
        s.events.get(&id).and_then(|l| l.iter().rev().find(|e| e.kind == EventKind::Assistant)).map(|e| e.text.clone()).unwrap_or_default()
    }

    pub fn pending_questions(&self) -> Vec<QuestionRequest> {
        let s = self.lock();
        let mut list = vec![];
        for run in &s.runs {
            for q in s.questions.get(&run.id).into_iter().flatten() {
                list.push(Self::question_view(run, q));
            }
        }
        list
    }

    fn question_view(run: &WorkspaceRun, q: &PendingQuestion) -> QuestionRequest {
        QuestionRequest {
            id: format!("runq:{}:{}", run.id, q.id),
            session_key: format!("run:{}", run.id),
            agent_name: run.provider.display_name().into(),
            project: run.title.clone(),
            items: q.items.clone(),
            restored: q.restored,
        }
    }

    /// Andere actieve sessies in dezelfde map: gelijktijdig bewerken kan botsen.
    fn active_sharing(s: &Inner, directory: &str, except: Option<Uuid>) -> Option<WorkspaceRun> {
        let target = paths::normalize(directory);
        s.runs.iter().find(|r| Some(r.id) != except && r.status.is_active() && paths::normalize(&r.working_directory) == target).cloned()
    }

    // MARK: Project bekijken

    /// Wat "Nieuwe sessie" van een map moet weten. Blokkeert even (git): draai op de achtergrond.
    pub fn inspect_project(&self, path: &str) -> ProjectInfo {
        let normalized = paths::normalize(path);
        let verdict = paths::verdict(&normalized);
        let mut info = ProjectInfo {
            path: normalized.clone(),
            name: crate::agents::text::project_name(&normalized),
            verdict,
            verdict_message: verdict.message(&normalized),
            repo_root: None,
            current_branch: None,
            branches: vec![],
            default_base: None,
            has_commits: false,
            dirty_files: 0,
            is_worktree: false,
        };
        let Some(git) = &self.git else { return info };
        if verdict != Verdict::Ok {
            return info;
        }
        let Some(root) = git.repository_root(&normalized) else { return info };
        info.repo_root = Some(root.clone());
        let current = git.current_branch(&root);
        info.current_branch = current.clone();
        info.has_commits = git.has_commits(&root);
        if let Ok((local, remote)) = git.branches(&root) {
            info.default_base = git.default_base_branch(&root, Some(&local), current);
            info.branches = local.into_iter().chain(remote).collect();
        }
        info.dirty_files = git.changed_file_count(&root).unwrap_or(0);
        if let Some(common) = git.common_directory(&root) {
            let parent = Path::new(&common).parent().map(|p| paths::normalize(&p.to_string_lossy())).unwrap_or_default();
            info.is_worktree = parent != paths::normalize(&root);
        }
        if let Some(base) = info.default_base.clone().filter(|b| b.contains('/')) {
            if self.should_refresh_remote_base(&root, &base, Utc::now()) {
                let git = Clone::clone(git);
                let root = root.clone();
                self.runtime.spawn_blocking(move || {
                    let _ = git.refresh_remote_base(&base, &root, Duration::from_secs(20));
                });
            }
        }
        info
    }

    // MARK: Nieuwe sessie

    /// Controleert de invoer, zet map of worktree klaar en start de agent. Voor een worktree opent de sessie direct
    /// met een live checklist (`WorktreeSetupProgress`, AG-94): ophalen van de basisbranch (max 5 s), uitchecken,
    /// eventuele setup-scripts (`nook.json`), en daarna de agent.
    pub fn start(self: &Arc<Self>, config: NewRunConfig, allow_shared_folder: bool) -> Result<Uuid, String> {
        if let Some(problem) = config.problem() {
            return Err(problem.message().into());
        }
        // Another machine over SSH: its folder is a path there, checked there.
        if !config.machine_id.trim().is_empty() {
            return self.start_remote(config);
        }
        let project = paths::normalize(&config.project_path);
        let verdict = paths::verdict(&project);
        if verdict != Verdict::Ok {
            return Err(verdict.message(&project));
        }
        self.check_supported(config.provider)?;
        let executable = self.resolve_executable(config.provider, &config.profile_id).ok_or_else(|| {
            trf("{agent} staat niet op deze computer.", "{agent} is not on this computer.", &[("agent", &config.provider.display_name())])
        })?;
        let id = Uuid::new_v4();
        let mut working = project.clone();
        let repo_root = self.git.as_ref().and_then(|g| g.repository_root(&project));
        let mut branch = None;
        let mut worktree = None;
        if config.isolation == IsolationMode::Worktree {
            let _git = self.git.as_ref().ok_or(tr(
                "Git is niet gevonden. Installeer git en probeer het opnieuw.",
                "Git was not found. Install git and try again.",
            ))?;
            let root = repo_root.clone().ok_or(tr("Deze map is geen git-repository.", "This folder is not a git repository."))?;
            let root_folder = if config.worktree_root.is_empty() { (self.hooks.worktree_root)() } else { config.worktree_root.clone() };
            let repo_name = crate::agents::text::project_name(&root);
            let reserved: HashSet<String> = self.lock().runs.iter().filter_map(|r| r.worktree_path.clone()).collect();
            let path = worktree_path(&paths::normalize(&root_folder), &repo_name, &slug(&config.branch_name.replace('/', "-"), 60), |p| {
                reserved.contains(p) || Path::new(p).exists()
            });
            working = path.clone();
            worktree = Some(path);
            branch = Some(config.branch_name.clone());
        } else {
            if !allow_shared_folder {
                if let Some(other) = Self::active_sharing(&self.lock(), &project, None) {
                    return Err(trf(
                        "De sessie '{title}' werkt al in deze map. Kies een worktree, of bevestig dat ze de map mogen delen.",
                        "The session '{title}' already works in this folder. Choose a worktree, or confirm that they may share the folder.",
                        &[("title", &other.title)],
                    ));
                }
            }
            if repo_root.is_some() {
                branch = self.git.as_ref().and_then(|g| g.current_branch(&project));
            }
        }
        let now = Utc::now();
        let title = config.title.trim();
        let primary_project = repo_root.clone().unwrap_or_else(|| project.clone());
        let extra_projects = super::session_projects::SessionProjects::sanitized(&config.extra_projects, &working, &primary_project);
        let (first_prompt, extra_projects_told) = if !config.task.trim().is_empty() {
            if let Some(note) = super::session_projects::SessionProjects::pending_note(&extra_projects, None, &working) {
                (super::session_projects::SessionProjects::attach_note(&note, &config.task), Some(extra_projects.clone()))
            } else {
                (config.task.clone(), None)
            }
        } else {
            (config.task.clone(), None)
        };
        let mut run = WorkspaceRun {
            id,
            title: if title.is_empty() { title_from(&config.task, 60) } else { title.into() },
            task: config.task.clone(),
            provider: config.provider,
            profile_id: config.profile_id.clone(),
            model: config.model.trim().into(),
            resolved_model: None,
            mode: config.mode,
            permission: config.permission,
            isolation: config.isolation,
            project_path: primary_project,
            working_directory: working,
            repo_root: repo_root.clone(),
            branch: branch.clone(),
            base_branch: (config.isolation == IsolationMode::Worktree).then(|| config.base_branch.clone()),
            worktree_path: worktree.clone(),
            instructions: config.instructions.clone(),
            status: RunStatus::Preparing,
            status_detail: None,
            provider_session_id: None,
            created_at: now,
            updated_at: now,
            archived: false,
            usage: RunUsage::default(),
            turn_started_at: Some(now),
            reviewed_at: None,
            last_change_at: None,
            changed_files: None,
            lines_added: None,
            lines_removed: None,
            checkpoints: vec![],
            limited_at: None,
            limit_reset_at: None,
            auto_resume: false,
            effort: config.effort.clone(),
            pending_handoff: None,
            conversation: None,
            pending_rollback: None,
            goal: None,
            compacting: false,
            tasks: None,
            restart: Default::default(),
            prompt_cache: None,
            extra_projects,
            extra_projects_told,
            other_projects: vec![],
            remote: None,
        };
        if worktree.is_none() && rollback::can_roll_back(run.provider) {
            run.checkpoints.push(RunCheckpoint { r#ref: String::new(), date: Utc::now(), conversation: Some(ConversationMark::empty()) });
        }
        let mut out = Out::default();
        {
            let mut s = self.lock();
            s.runs.insert(0, run);
            s.events.insert(id, vec![]);
            s.dirty_runs = true;
            if let Some(path) = &worktree {
                s.worktree_setups.insert(id, WorktreeSetupProgress::new(now));
                Self::append(
                    &mut s,
                    id,
                    RunEvent::new(
                        EventKind::System,
                        trf(
                            "Worktree gemaakt: branch {branch} in {path}",
                            "Worktree created: branch {branch} in {path}",
                            &[("branch", &branch.clone().unwrap_or_default()), ("path", &crate::agents::tilde(path))],
                        ),
                    ),
                    &mut out,
                );
                if !config.task.trim().is_empty() {
                    Self::append(&mut s, id, RunEvent::new(EventKind::User, config.task.clone()), &mut out);
                }
            }
            out.push(ManagerEvent::Changed);
        }
        self.emit(out);
        if let (Some(path), Some(root)) = (worktree, repo_root) {
            self.prepare_worktree_and_launch(id, root, path, branch.unwrap_or_default(), config.base_branch, first_prompt, executable);
        } else {
            self.launch_turn(id, first_prompt, executable, true);
        }
        Ok(id)
    }

    /// Creates the session's worktree asynchronously, updating [`WorktreeSetupProgress`] after each real step:
    /// 5-second capped remote-base fetch, `git worktree add`, `nook.json` setup scripts (blocking when `async: false`),
    /// initial checkpoint, and launching the first turn (`prepareWorktreeAndLaunch` on macOS, AG-94).
    #[allow(clippy::too_many_arguments)]
    fn prepare_worktree_and_launch(
        self: &Arc<Self>,
        id: Uuid,
        root: String,
        path: String,
        branch: String,
        base: String,
        prompt: String,
        executable: String,
    ) {
        let Some(git) = self.git.clone() else { return };
        let refresh_base = self.should_refresh_remote_base(&root, &base, Utc::now());
        let manager = self.clone();
        let handle = self.runtime.spawn(async move {
            let fetches = refresh_base && base.contains('/');
            if fetches {
                manager.setup_step(id, |p| p.begin(SetupStep::FetchBase, Utc::now()));
                let git_fetch = Clone::clone(&git);
                let base_fetch = base.clone();
                let root_fetch = root.clone();
                let fetched =
                    tokio::task::spawn_blocking(move || git_fetch.refresh_remote_base(&base_fetch, &root_fetch, START_FETCH_TIMEOUT)).await;
                if let Ok(result) = fetched {
                    let checkout_start = Utc::now();
                    manager.setup_step(id, |p| {
                        p.record_fetch(&result, &base, checkout_start);
                        p.begin(SetupStep::CheckOut, checkout_start);
                    });
                } else {
                    manager.setup_step(id, |p| p.begin(SetupStep::CheckOut, Utc::now()));
                }
            } else {
                let now = Utc::now();
                manager.setup_step(id, |p| {
                    p.skip(SetupStep::FetchBase);
                    if base.contains('/') {
                        p.note_fetched_recently(&base);
                    } else {
                        p.note_local_base(&base);
                    }
                    p.begin(SetupStep::CheckOut, now);
                });
            }

            let git_wt = Clone::clone(&git);
            let root_wt = root.clone();
            let path_wt = path.clone();
            let branch_wt = branch.clone();
            let base_wt = base.clone();
            let created = tokio::task::spawn_blocking(move || git_wt.add_worktree(&root_wt, &path_wt, &branch_wt, &base_wt)).await;
            let err = match created {
                Ok(Ok(())) => None,
                Ok(Err(e)) => Some(e.0),
                Err(e) => Some(e.to_string()),
            };
            if let Some(message) = err {
                let mut out = Out::default();
                {
                    let mut s = manager.lock();
                    s.prepare_tasks.remove(&id);
                    if !s.runs.iter().any(|r| r.id == id) {
                        return;
                    }
                    if let Some(progress) = s.worktree_setups.get_mut(&id) {
                        let step = if progress.is_running(SetupStep::FetchBase) { SetupStep::FetchBase } else { SetupStep::CheckOut };
                        progress.fail(step, message.clone());
                    }
                    Self::update(&mut s, id, |r| {
                        r.worktree_path = None;
                        r.working_directory = root.clone();
                        r.move_to(RunStatus::Failed, Some(message.clone()), Utc::now());
                    });
                    Self::append(&mut s, id, RunEvent::new(EventKind::Error, message), &mut out);
                    out.push(ManagerEvent::Changed);
                }
                manager.emit(out);
                return;
            }

            manager.setup_step(id, |p| {
                p.finish(SetupStep::CheckOut, Utc::now());
                p.note_checkout(&branch, &base, &crate::agents::tilde(&path));
            });

            if !manager.run(id).is_some_and(|r| r.status == RunStatus::Preparing) {
                return;
            }

            let path_scripts = path.clone();
            let (loaded, project) = tokio::task::spawn_blocking(move || {
                (terminal::load_scripts(&path_scripts), project_script_trust::project_key(&path_scripts))
            })
            .await
            .unwrap_or_default();
            let (scripts, holds_agent) = terminal::setup_scripts(&loaded);

            if !manager.run(id).is_some_and(|r| r.status == RunStatus::Preparing) {
                return;
            }

            let holds = holds_agent && !prompt.trim().is_empty();
            let asking = manager.script_trust.untrusted(&scripts, &project);
            manager.setup_step(id, |p| {
                if scripts.is_empty() {
                    p.skip(SetupStep::RunSetup);
                    p.note_no_script();
                } else {
                    p.begin(SetupStep::RunSetup, Utc::now());
                    for script in &scripts {
                        p.note_script(&script.name, script.async_run);
                    }
                    if !asking.is_empty() {
                        p.note_script_approval();
                    }
                }
            });

            if !holds {
                manager.lock().prepare_tasks.remove(&id);
                manager.start_first_turn(id, prompt.clone(), executable.clone());
            }

            // Capture the initial checkpoint at HEAD while any untrusted setup scripts wait for approval.
            // Recording happens immediately inside the checkpoint future so it never blocks on the user's answer.
            let approval_fut = manager.approved_setup_scripts(id, &path, &project, &scripts);
            let checkpoint_fut = {
                let manager_cp = Arc::clone(&manager);
                let git_cp = Clone::clone(&git);
                let path_cp = path.clone();
                let cp_ref = git::checkpoint_ref(&id.to_string(), 0);
                async move {
                    let cp_ref_run = cp_ref.clone();
                    let made_cp =
                        tokio::task::spawn_blocking(move || git_cp.checkpoint_head(&path_cp, &cp_ref_run).is_ok()).await.unwrap_or(false);
                    if made_cp {
                        let mut s = manager_cp.lock();
                        Self::update(&mut s, id, |r| {
                            if !r.checkpoints.iter().any(|c| c.r#ref == cp_ref) {
                                r.checkpoints.insert(
                                    0,
                                    RunCheckpoint { r#ref: cp_ref, date: Utc::now(), conversation: Some(ConversationMark::empty()) },
                                );
                            }
                        });
                    }
                }
            };
            let (allowed, ()) = tokio::join!(approval_fut, checkpoint_fut);

            if manager.run(id).is_none() {
                return;
            }

            let failure = manager.start_setup_scripts(id, &path, &allowed).await;
            manager.setup_step(id, |p| {
                if !p.is_running(SetupStep::RunSetup) {
                    return;
                }
                if let Some(msg) = &failure {
                    p.fail(SetupStep::RunSetup, msg.clone());
                } else {
                    p.finish(SetupStep::RunSetup, Utc::now());
                }
            });

            if !holds || !manager.run(id).is_some_and(|r| r.status == RunStatus::Preparing) {
                return;
            }
            manager.lock().prepare_tasks.remove(&id);
            if let Some(msg) = failure {
                let mut out = Out::default();
                {
                    let mut s = manager.lock();
                    Self::update(&mut s, id, |r| {
                        r.move_to(RunStatus::Failed, Some(msg.clone()), Utc::now());
                    });
                    Self::append(&mut s, id, RunEvent::new(EventKind::Error, msg), &mut out);
                    out.push(ManagerEvent::Changed);
                }
                manager.emit(out);
                return;
            }
            manager.start_first_turn(id, prompt, executable);
        });
        let mut s = self.lock();
        if let Some(prev) = s.prepare_tasks.insert(id, handle.abort_handle()) {
            prev.abort();
        }
    }

    /// Gates setup scripts through [`ProjectScriptApprovals`]: already-trusted scripts run right away, untrusted ones
    /// wait for user approval, and any skipped script is logged in the session timeline without failing the session.
    async fn approved_setup_scripts(&self, id: Uuid, path: &str, project: &str, scripts: &[ProjectScript]) -> Vec<ProjectScript> {
        if scripts.is_empty() {
            return Vec::new();
        }
        let outcome =
            self.script_approvals.allowed(scripts, path, project, ScriptApprovalPurpose::Setup, Some(id), Some(format!("run:{id}"))).await;
        if !outcome.skipped.is_empty() {
            let mut out = Out::default();
            {
                let mut s = self.lock();
                for script in &outcome.skipped {
                    Self::append(
                        &mut s,
                        id,
                        RunEvent::new(
                            EventKind::System,
                            trf("Setup-script overgeslagen: {name}", "Setup script skipped: {name}", &[("name", &script.name)]),
                        ),
                        &mut out,
                    );
                }
            }
            self.emit(out);
        }
        outcome.run
    }

    fn start_first_turn(self: &Arc<Self>, id: Uuid, prompt: String, executable: String) {
        if prompt.trim().is_empty() {
            self.setup_step(id, |p| p.skip(SetupStep::StartAgent));
            let mut out = Out::default();
            {
                let mut s = self.lock();
                Self::update(&mut s, id, |r| {
                    r.status = RunStatus::Completed;
                    r.turn_started_at = None;
                });
                out.push(ManagerEvent::Changed);
            }
            self.emit(out);
        } else {
            self.setup_step(id, |p| p.begin(SetupStep::StartAgent, Utc::now()));
            self.launch_turn(id, prompt, executable, false);
        }
    }

    /// Runs `runOnWorktreeCreate` scripts in visible terminals and waits for any `"async": false` scripts to exit.
    /// Returns `None` on success (or if no script blocks), or an error string if a blocking script fails or is closed.
    async fn start_setup_scripts(&self, id: Uuid, path: &str, scripts: &[ProjectScript]) -> Option<String> {
        type WaitingScript = (String, std::path::PathBuf, Box<dyn Fn() -> bool + Send + Sync>);
        let mut waiting: Vec<WaitingScript> = Vec::new();
        for script in scripts {
            if script.async_run {
                let _ = self.run_setup_script(path, &script.command, &script.name);
                let mut out = Out::default();
                Self::append(
                    &mut self.lock(),
                    id,
                    RunEvent::new(
                        EventKind::System,
                        trf("Setup-script gestart: {name}", "Setup script started: {name}", &[("name", &script.name)]),
                    ),
                    &mut out,
                );
                self.emit(out);
                continue;
            }
            let status_path = std::env::temp_dir().join(format!("nook-setup-{}", Uuid::new_v4()));
            let wrapped = terminal::blocking_command(&script.command, &status_path.to_string_lossy(), cfg!(windows));
            let Some(is_open) = self.run_setup_script(path, &wrapped, &script.name) else {
                continue;
            };
            let mut out = Out::default();
            Self::append(
                &mut self.lock(),
                id,
                RunEvent::new(
                    EventKind::System,
                    trf("Wacht op setup-script: {name}", "Waiting for setup script: {name}", &[("name", &script.name)]),
                ),
                &mut out,
            );
            self.emit(out);
            waiting.push((script.name.clone(), status_path, is_open));
        }
        let mut failure: Option<String> = None;
        for (name, status_path, is_open) in waiting {
            loop {
                let still_open = is_open();
                let bytes = std::fs::read(&status_path).ok();
                if let Some(code) = terminal::exit_status(bytes.as_deref()) {
                    if code != 0 && failure.is_none() {
                        failure = Some(trf(
                            "Setup-script '{name}' mislukte (afsluitcode {code}).",
                            "Setup script '{name}' failed (exit code {code}).",
                            &[("name", &name), ("code", &code)],
                        ));
                    }
                    break;
                }
                if !still_open {
                    if failure.is_none() {
                        failure = Some(trf(
                            "Setup-script '{name}' is gesloten voordat het klaar was.",
                            "Setup script '{name}' was closed before it finished.",
                            &[("name", &name)],
                        ));
                    }
                    break;
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            let _ = std::fs::remove_file(&status_path);
        }
        failure
    }

    /// Every agent runs here: Claude Code over its stream, Codex over app-server, the rest over ACP (`driver`).
    fn check_supported(&self, _provider: RunProvider) -> Result<(), String> {
        Ok(())
    }

    /// Neemt een bestaand gesprek van een agent over als sessie in Nook. Er start nog niets: het eerste bericht gaat
    /// verder met dat gesprek. `fork`: die eerste beurt wordt een kopie (alleen Claude Code), zodat een gesprek dat
    /// elders nog loopt nooit twee keer beschreven wordt. Al overgenomen? Dan die sessie.
    pub fn adopt(
        &self,
        provider: RunProvider,
        session_id: &str,
        profile_id: &str,
        directory: &str,
        title: &str,
        history: Vec<(EventKind, String)>,
        fork: bool,
    ) -> Result<Uuid, String> {
        if !fork {
            let mut s = self.lock();
            if let Some(existing) =
                s.runs.iter_mut().find(|r| r.provider == provider && r.provider_session_id.as_deref() == Some(session_id))
            {
                existing.archived = false;
                let id = existing.id;
                s.dirty_runs = true;
                return Ok(id);
            }
        }
        let project = paths::normalize(directory);
        let verdict = paths::verdict(&project);
        if verdict != Verdict::Ok {
            return Err(verdict.message(&project));
        }
        self.check_supported(provider)?;
        if self.resolve_executable(provider, profile_id).is_none() {
            return Err(trf(
                "{agent} staat niet op deze computer.",
                "{agent} is not on this computer.",
                &[("agent", &provider.display_name())],
            ));
        }
        let repo_root = self.git.as_ref().and_then(|g| g.repository_root(&project));
        let branch = repo_root.as_ref().and_then(|_| self.git.as_ref().and_then(|g| g.current_branch(&project)));
        let id = Uuid::new_v4();
        let now = Utc::now();
        let clean = title.trim();
        let run = WorkspaceRun {
            id,
            title: if clean.is_empty() { crate::agents::text::project_name(&project) } else { title_from(clean, 60) },
            task: clean.into(),
            provider,
            profile_id: profile_id.into(),
            model: String::new(),
            resolved_model: None,
            mode: ExecutionMode::Agent,
            permission: PermissionPolicy::AcceptEdits,
            isolation: IsolationMode::Folder,
            project_path: project.clone(),
            working_directory: project,
            repo_root,
            branch,
            base_branch: None,
            worktree_path: None,
            instructions: String::new(),
            status: RunStatus::Completed,
            status_detail: None,
            provider_session_id: Some(session_id.into()),
            created_at: now,
            updated_at: now,
            archived: false,
            usage: RunUsage::default(),
            turn_started_at: None,
            reviewed_at: None,
            last_change_at: None,
            changed_files: None,
            lines_added: None,
            lines_removed: None,
            checkpoints: vec![],
            limited_at: None,
            limit_reset_at: None,
            auto_resume: false,
            effort: None,
            pending_handoff: None,
            conversation: None,
            pending_rollback: None,
            goal: None,
            compacting: false,
            tasks: None,
            restart: Default::default(),
            prompt_cache: None,
            extra_projects: vec![],
            extra_projects_told: None,
            other_projects: vec![],
            remote: None,
        };
        let mut out = Out::default();
        {
            let mut s = self.lock();
            s.runs.insert(0, run);
            s.events.insert(id, vec![]);
            if fork {
                s.fork_next.insert(id);
            }
            for (kind, text) in history.into_iter().filter(|(_, t)| !t.is_empty()) {
                let mut e = RunEvent::new(kind, text);
                if kind == EventKind::Assistant {
                    e.state = Some(EventState::Done);
                }
                Self::append(&mut s, id, e, &mut out);
            }
            let text = if fork {
                trf(
                    "Kopie in Nook: je volgende bericht start een kopie van dit gesprek met {agent}; het origineel loopt ongestoord door.",
                    "Copy in Nook: your next message starts a copy of this conversation with {agent}; the original carries on undisturbed.",
                    &[("agent", &provider.display_name())],
                )
            } else {
                trf(
                    "Overgenomen in Nook: dit gesprek gaat hier verder met {agent}.",
                    "Taken over in Nook: this conversation continues here with {agent}.",
                    &[("agent", &provider.display_name())],
                )
            };
            Self::append(&mut s, id, RunEvent::new(EventKind::System, text), &mut out);
            s.dirty_runs = true;
        }
        out.push(ManagerEvent::Changed);
        self.emit(out);
        Ok(id)
    }

    /// Hoe de volgende beurt draait: modus, rechten, model en redeneerniveau. Alleen tussen beurten.
    pub fn configure(
        &self,
        id: Uuid,
        mode: Option<ExecutionMode>,
        permission: Option<PermissionPolicy>,
        model: Option<String>,
        effort: Option<Option<String>>,
    ) {
        let mut s = self.lock();
        let Some(run) = s.runs.iter_mut().find(|r| r.id == id) else { return };
        if run.status.is_active() {
            return;
        }
        if let Some(m) = mode {
            run.mode = m;
        }
        if let Some(p) = permission.filter(|p| run.provider.capabilities().policies.contains(p)) {
            run.permission = p;
        }
        if let Some(m) = model {
            run.model = m.trim().into();
        }
        if let Some(e) = effort {
            run.effort = e.filter(|e| !e.is_empty());
        }
        s.dirty_runs = true;
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    // MARK: Beurten

    /// Een vervolgbericht. Kan alleen als de vorige beurt klaar is; anders gaat het in de wachtrij.
    pub fn send(self: &Arc<Self>, id: Uuid, text: &str) -> Result<(), String> {
        let clean = text.trim().to_string();
        if clean.is_empty() {
            return Err(tr("Leeg bericht.", "Empty message.").into());
        }
        // `/goal <text>`, `/goal clear`, or empty `/goal` (AG-67): updates the session's goal strip immediately.
        if let Some(cmd) = super::context_usage::parse_goal_command(&clean) {
            let next = match cmd {
                super::context_usage::GoalCommand::Set(obj) => Some(obj),
                super::context_usage::GoalCommand::Clear => None,
            };
            let saved = self.set_goal(id, next)?;
            let note = match saved {
                Some(ref goal) => trf("Doel ingesteld: {goal}", "Goal set: {goal}", &[("goal", goal)]),
                None => tr("Doel gewist.", "Goal cleared.").into(),
            };
            let mut out = Out::default();
            {
                let mut s = self.lock();
                Self::load_timeline(&self.store, &mut s, id);
                Self::append(&mut s, id, RunEvent::new(EventKind::System, note).with_tool(super::context_usage::GOAL_TOOL), &mut out);
            }
            self.emit(out);
            return Ok(());
        }
        let (run, busy) = {
            let mut s = self.lock();
            // Je gaat zelf verder: wat achter een fout of stop wachtte, gaat na deze beurt weer door.
            if let Some(q) = s.queues.get_mut(&id) {
                q.resume();
            }
            let run = s
                .runs
                .iter()
                .find(|r| r.id == id)
                .cloned()
                .ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
            let busy = !run.can_continue() || s.has_active_driver(id);
            (run, busy)
        };
        if busy {
            self.enqueue(id, &clean);
            return Ok(());
        }
        let executable = self.turn_executable(&run).ok_or_else(|| {
            trf("{agent} staat niet op deze computer.", "{agent} is not on this computer.", &[("agent", &run.provider.display_name())])
        })?;
        // A folder on another machine is not on this computer; the agent there finds it, or says it is gone.
        let folder_verdict = if run.remote.is_none() { paths::verdict(&run.working_directory) } else { Verdict::Ok };
        if folder_verdict != Verdict::Ok {
            let message = trf(
                "De werkmap bestaat niet meer: {dir}",
                "The working folder no longer exists: {dir}",
                &[("dir", &run.working_directory)],
            );
            let mut out = Out::default();
            {
                let mut s = self.lock();
                Self::append(&mut s, id, RunEvent::new(EventKind::Error, message.clone()), &mut out);
                if folder_verdict == Verdict::Missing {
                    s.git.insert(id, GitSnapshot { error: Some(message.clone()), folder_gone: true, ..Default::default() });
                    out.push(ManagerEvent::Changed);
                }
            }
            self.emit(out);
            return Err(message);
        }
        let noted = if clean.starts_with('/') { clean.clone() } else { self.with_extra_projects_note(id, &clean) };
        let prompt = match &run.pending_handoff {
            Some(handoff) => format!("{handoff}\n\n{noted}"),
            None => noted,
        };
        let compacting = super::context_usage::is_compact_command(&clean);
        self.launch_turn(id, prompt, executable, true);
        if compacting {
            let mut out = Out::default();
            Self::compaction_started(&mut self.lock(), id, &mut out);
            self.emit(out);
        }
        Ok(())
    }

    /// Attaches an additional project folder to a local session (`addExtraProject` on macOS, AG-144).
    /// Returns `true` when the list changed.
    pub fn add_extra_project(self: &Arc<Self>, id: Uuid, path: &str) -> bool {
        let mut out = Out::default();
        let sync_opencode = {
            let mut s = self.lock();
            let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return false };
            if run.remote.is_some() {
                return false;
            }
            let Some(next) = super::session_projects::SessionProjects::adding_project(
                path,
                &run.working_directory,
                &run.project_path,
                &run.extra_projects,
            ) else {
                return false;
            };
            let clean = next.last().cloned().unwrap_or_else(|| path.to_string());
            let label = super::session_projects::SessionProjects::project_label(&clean);
            Self::update(&mut s, id, |r| {
                r.extra_projects = next;
            });
            Self::load_timeline(&self.store, &mut s, id);
            Self::append(
                &mut s,
                id,
                RunEvent::new(EventKind::System, trf("Project {name} toegevoegd", "Added project {name}", &[("name", &label)]))
                    .with_tool("projects")
                    .with_detail(clean),
                &mut out,
            );
            out.push(ManagerEvent::Changed);
            s.opencode_links.get(&id).and_then(|l| l.session_id.as_ref()).is_some()
        };
        self.emit(out);
        if sync_opencode {
            let manager = Arc::clone(self);
            self.runtime.spawn(async move {
                manager.apply_opencode_settings(id).await;
            });
        }
        true
    }

    /// Detaches an additional project folder from a local session (`removeExtraProject` on macOS, AG-144).
    /// Returns `true` when the list changed.
    pub fn remove_extra_project(self: &Arc<Self>, id: Uuid, path: &str) -> bool {
        let mut out = Out::default();
        let sync_opencode = {
            let mut s = self.lock();
            let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return false };
            if run.remote.is_some() {
                return false;
            }
            let Some(next) = super::session_projects::SessionProjects::removing_project(path, &run.extra_projects) else {
                return false;
            };
            let clean = super::session_projects::SessionProjects::normalized(path);
            let detail = if clean.is_empty() { path.to_string() } else { clean };
            let label = super::session_projects::SessionProjects::project_label(&detail);
            Self::update(&mut s, id, |r| {
                r.extra_projects = next;
                if let Some(trimmed) = super::session_projects::SessionProjects::removing_project(path, &r.other_projects) {
                    r.other_projects = trimmed;
                }
            });
            Self::load_timeline(&self.store, &mut s, id);
            Self::append(
                &mut s,
                id,
                RunEvent::new(EventKind::System, trf("Project {name} verwijderd", "Removed project {name}", &[("name", &label)]))
                    .with_tool("projects")
                    .with_detail(detail),
                &mut out,
            );
            out.push(ManagerEvent::Changed);
            s.opencode_links.get(&id).and_then(|l| l.session_id.as_ref()).is_some()
        };
        self.emit(out);
        if sync_opencode {
            let manager = Arc::clone(self);
            self.runtime.spawn(async move {
                manager.apply_opencode_settings(id).await;
            });
        }
        true
    }

    /// Toggles an additional project folder on a local session. Returns `true` if now attached, `false` if detached.
    pub fn toggle_extra_project(self: &Arc<Self>, id: Uuid, path: &str) -> bool {
        let already = self
            .run(id)
            .is_some_and(|r| r.extra_projects.iter().any(|p| super::session_projects::SessionProjects::is_same_project(p, path)));
        if already {
            self.remove_extra_project(id, path);
            false
        } else {
            self.add_extra_project(id, path)
        }
    }

    /// Lists a local session under another project (`WorkspaceManager+Relocation.moveSession`, AG-145).
    /// The agent keeps working in its own folder (or worktree), so a running session can move too.
    /// Returns the cleaned destination project path when the session moved.
    pub fn move_session(self: &Arc<Self>, id: Uuid, to_project: &str) -> Option<String> {
        let moved_path = {
            let mut s = self.lock();
            let run = s.runs.iter().find(|r| r.id == id)?.clone();
            let moved = super::session_relocation::moved_run(&run, to_project)?;
            let dest = moved.project_path.clone();
            Self::update(&mut s, id, |r| {
                r.project_path = dest.clone();
            });
            dest
        };
        self.emit(Out(vec![ManagerEvent::Changed]));
        Some(moved_path)
    }

    /// True when the local, non-worktree session's working folder is gone from disk (moved or renamed),
    /// so its menus offer "Locate folder…" (`WorkspaceManager+Relocation.folderGone`, AG-145).
    pub fn folder_gone(&self, id: Uuid) -> bool {
        let s = self.lock();
        let Some(run) = s.runs.iter().find(|r| r.id == id) else { return false };
        if run.remote.is_some() || run.worktree_path.is_some() {
            return false;
        }
        s.git.get(&id).is_some_and(|g| g.folder_gone) || paths::verdict(&run.working_directory) == Verdict::Missing
    }

    /// IDs of local, non-worktree sessions whose working folder is currently gone from disk.
    pub fn folder_gone_runs(&self) -> Vec<Uuid> {
        let candidates: Vec<(Uuid, String, bool)> = {
            let s = self.lock();
            s.runs
                .iter()
                .filter(|r| r.remote.is_none() && r.worktree_path.is_none())
                .map(|r| (r.id, r.working_directory.clone(), s.git.get(&r.id).is_some_and(|g| g.folder_gone)))
                .collect()
        };
        candidates
            .into_iter()
            .filter(|(_, dir, flagged)| *flagged || paths::verdict(dir) == Verdict::Missing)
            .map(|(id, _, _)| id)
            .collect()
    }

    /// "Locate folder…": points every idle local session whose folders lie in `old` at `new`,
    /// clears stale git snapshots, and triggers a fresh git read for each moved session (`relinkProject`, AG-145).
    /// Returns how many sessions moved along.
    pub fn relink_project(self: &Arc<Self>, old: &str, new: &str) -> usize {
        let moved: Vec<Uuid> = {
            let mut s = self.lock();
            let updates: Vec<(Uuid, WorkspaceRun)> = s
                .runs
                .iter()
                .filter(|r| !r.status.is_active())
                .filter_map(|r| super::session_relocation::relinked_run(r, old, new).map(|next| (r.id, next)))
                .collect();
            let mut ids = Vec::with_capacity(updates.len());
            for (id, relinked) in updates {
                Self::update(&mut s, id, |r| {
                    r.project_path = relinked.project_path;
                    r.working_directory = relinked.working_directory;
                    r.repo_root = relinked.repo_root;
                    r.worktree_path = relinked.worktree_path;
                    r.extra_projects = relinked.extra_projects;
                    r.other_projects = relinked.other_projects;
                });
                s.git.remove(&id);
                ids.push(id);
            }
            ids
        };
        if !moved.is_empty() {
            self.emit(Out(vec![ManagerEvent::Changed]));
        }
        for id in &moved {
            self.refresh_git(*id);
        }
        moved.len()
    }

    fn with_extra_projects_note(&self, id: Uuid, text: &str) -> String {
        let mut s = self.lock();
        let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return text.to_string() };
        if run.remote.is_some() {
            return text.to_string();
        }
        let Some(note) = super::session_projects::SessionProjects::pending_note(
            &run.extra_projects,
            run.extra_projects_told.as_deref(),
            &run.working_directory,
        ) else {
            return text.to_string();
        };
        Self::update(&mut s, id, |r| {
            r.extra_projects_told = Some(run.extra_projects.clone());
        });
        super::session_projects::SessionProjects::attach_note(&note, text)
    }

    /// Bewaart een bericht voor als de huidige beurt klaar is: je typt door terwijl de agent werkt.
    pub fn enqueue(&self, id: Uuid, text: &str) {
        let mut s = self.lock();
        let q = s.queues.entry(id).or_default();
        q.enqueue(text);
        s.dirty_queues = true;
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    pub fn remove_queued(&self, id: Uuid, message: Uuid) {
        let mut s = self.lock();
        if let Some(q) = s.queues.get_mut(&id) {
            q.remove(message);
        }
        s.dirty_queues = true;
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    pub fn move_queued(&self, id: Uuid, message: Uuid, to_index: i64) {
        let mut s = self.lock();
        if let Some(q) = s.queues.get_mut(&id) {
            q.move_to(message, to_index);
        }
        s.dirty_queues = true;
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    pub fn edit_queued(&self, id: Uuid, message: Uuid, text: &str) {
        let mut s = self.lock();
        if let Some(q) = s.queues.get_mut(&id) {
            q.edit(message, text);
        }
        s.dirty_queues = true;
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    /// Stuurt het eerste bericht uit de wachtrij nu (na een stop of fout, als de wachtrij op jou wacht).
    pub fn send_queued_now(self: &Arc<Self>, id: Uuid) {
        let next = {
            let mut s = self.lock();
            let active = s.runs.iter().find(|r| r.id == id).is_none_or(|r| r.status.is_active()) || s.has_active_driver(id);
            if active {
                return;
            }
            let Some(q) = s.queues.get_mut(&id) else { return };
            q.resume();
            let next = q.next(false);
            s.dirty_queues = true;
            next
        };
        if let Some(m) = next {
            let _ = self.send(id, &m.text);
        }
    }

    /// Neemt een bericht uit de wachtrij nu mee in de lopende beurt (alleen Claude Code kan bijsturen).
    pub fn steer_queued(&self, id: Uuid, message: Uuid) {
        let text = {
            let mut s = self.lock();
            let Some(q) = s.queues.get_mut(&id) else { return };
            let text = q.promote_to_steer(message);
            s.dirty_queues = true;
            text
        };
        if let Some(t) = text {
            if !self.steer(id, &t) {
                self.enqueue(id, &t);
            }
        }
    }

    /// Stuurt een bericht in de lopende beurt van Claude Code (`priority: "now"`).
    pub fn steer(&self, id: Uuid, text: &str) -> bool {
        let mut out = Out::default();
        let ok = {
            let mut s = self.lock();
            let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return false };
            let provider = Some(run.provider);
            if !run.provider.capabilities().steering {
                return false;
            }
            let Some(input) = s.processes.get(&id).and_then(|p| p.input.clone()) else { return false };
            let pending_projects = if run.remote.is_none() && !text.trim().starts_with('/') {
                super::session_projects::SessionProjects::pending_note(
                    &run.extra_projects,
                    run.extra_projects_told.as_deref(),
                    &run.working_directory,
                )
            } else {
                None
            };
            let wire = match &pending_projects {
                Some(note) => super::session_projects::SessionProjects::attach_note(note, text),
                None => text.to_string(),
            };
            // Over a driver (Codex's `turn/steer`) or Claude Code's stream; `None`: not now (`codex exec`, no turn yet).
            let lines = match s.processes.get_mut(&id).map(|p| p.driver.as_mut()) {
                Some(Some(d)) => d.steer(&wire),
                _ if provider == Some(RunProvider::Claude) => Some(vec![parsers::claude_user_message(&wire, true)]),
                _ => None,
            };
            let Some(lines) = lines else { return false };
            for line in lines {
                if input.send(Input::Line(line)).is_err() {
                    return false;
                }
            }
            if pending_projects.is_some() {
                Self::update(&mut s, id, |r| {
                    r.extra_projects_told = Some(run.extra_projects.clone());
                });
            }
            if provider == Some(RunProvider::Claude) {
                if let Some(t) = s.turns.get_mut(&id) {
                    t.steered = true;
                }
            }
            Self::finish_live_text(&mut s, id);
            // An agent that says when it read a steer (`echoes_steers`): the message waits marked until then.
            let mut event = RunEvent::new(EventKind::User, text).with_tool("steer");
            if provider.is_some_and(|p| p.capabilities().echoes_steers) {
                event.state = Some(EventState::Pending);
            }
            Self::append(&mut s, id, event, &mut out);
            true
        };
        self.emit(out);
        ok
    }

    /// The agent read a steered message (`SteerReceipts`): the oldest one still waiting with that text (or else the
    /// oldest waiting at all) is read.
    fn steer_read(s: &mut Inner, id: Uuid, text: &str, out: &mut Out) {
        let waiting =
            |e: &RunEvent| e.kind == EventKind::User && e.tool.as_deref() == Some("steer") && e.state == Some(EventState::Pending);
        let Some(list) = s.events.get(&id) else { return };
        let target =
            list.iter().find(|e| waiting(e) && e.text.trim() == text.trim()).or_else(|| list.iter().find(|e| waiting(e))).map(|e| e.id);
        if let Some(event_id) = target {
            Self::mutate(s, id, event_id, out, |e| e.state = Some(EventState::Done));
        }
    }

    /// The turn ended: a steer the agent never took in stays unread (`SteerReceipts` "not read").
    fn steers_unread(s: &mut Inner, id: Uuid, out: &mut Out) {
        let ids: Vec<_> = s
            .events
            .get(&id)
            .map(|l| {
                l.iter()
                    .filter(|e| e.kind == EventKind::User && e.tool.as_deref() == Some("steer") && e.state == Some(EventState::Pending))
                    .map(|e| e.id)
                    .collect()
            })
            .unwrap_or_default();
        for event_id in ids {
            Self::mutate(s, id, event_id, out, |e| e.state = Some(EventState::Expired));
        }
    }

    /// Probeert de vorige opdracht opnieuw (na een fout of een stop).
    pub fn retry(self: &Arc<Self>, id: Uuid) -> Result<(), String> {
        let last = {
            let mut s = self.lock();
            Self::load_timeline(&self.store, &mut s, id);
            let run = s
                .runs
                .iter()
                .find(|r| r.id == id)
                .cloned()
                .ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
            s.events.get(&id).and_then(|e| e.iter().rev().find(|e| e.kind == EventKind::User)).map(|e| e.text.clone()).unwrap_or(run.task)
        };
        self.send(id, &last)
    }

    fn launch_turn(self: &Arc<Self>, id: Uuid, prompt: String, executable: String, show_prompt: bool) {
        if self.lock().quitting {
            return;
        }
        if self.wait_for_capacity(id, &prompt, &executable, show_prompt) {
            return;
        }
        // Does this version of the agent have its server? Asked once per program, before the lock. Not for an agent on
        // another machine: its program is not here to ask, and an unknown answer uses the server.
        let remote = self.run(id).and_then(|r| r.remote);
        let executable = match &remote {
            Some(_) => self.run(id).map(|r| remote_start::remote_program(r.provider)).unwrap_or(executable),
            None => executable,
        };
        if remote.is_none() && self.uses_opencode_server(id, &executable) {
            self.launch_opencode_turn(id, prompt, executable, show_prompt);
            return;
        }
        if let Some(provider) = self.run(id).filter(|_| remote.is_none()).map(|r| r.provider) {
            driver::warm(provider, &executable);
        }
        // Resolve OTLP telemetry outside the mutex (may read settings/secrets/env).
        let telemetry = self.resolve_telemetry();
        let mut out = Out::default();
        let (spec, mut turn_driver, used_claude_rollback) = {
            let mut s = self.lock();
            if s.has_active_driver(id) {
                return;
            }
            // Een nieuwe beurt beëindigt elk wachten op een gebruikslimiet (van jou of het automatische).
            Self::clear_usage_limit(&mut s, id);
            Self::drop_finished_setup(&mut s, id);
            Self::load_timeline(&self.store, &mut s, id);
            let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return };
            let claude_rollback =
                run.pending_rollback.as_ref().filter(|p| !p.is_codex() && p.resume_session.is_some() && p.resume_at.is_some()).cloned();
            let (resume_session_id, fork_session, resume_at, used_claude_rollback) = match claude_rollback {
                Some(pending) => (pending.resume_session, true, pending.resume_at, true),
                None => (run.provider_session_id.clone(), s.fork_next.contains(&id), None, false),
            };
            let codex_rollback = run.pending_rollback.clone().filter(|p| p.is_codex());
            let account_environment = (self.hooks.account_environment)(&run.profile_id);
            let config_dir = account_environment.get("CLAUDE_CONFIG_DIR").map(String::as_str);
            let tool_search = if run.provider == RunProvider::Claude && run.remote.is_none() {
                let files = super::token_savings::ClaudeToolSearch::settings_files(&run.working_directory, config_dir);
                let env_val = std::env::var("ENABLE_TOOL_SEARCH").ok();
                let user_val = super::token_savings::ClaudeToolSearch::user_value(&files).or(env_val);
                super::token_savings::ClaudeToolSearch::override_value(user_val.as_deref()).map(String::from)
            } else {
                None
            };
            let tuning = if config_dir.unwrap_or("").trim().is_empty() {
                super::tuning::AppliedTuning::load_from(&super::tuning::AppliedTuning::file())
            } else {
                super::tuning::AppliedTuning::default()
            };
            let local_bridge = (self.hooks.bridge)();
            let remote_bridge = match &run.remote {
                Some(target) if local_bridge.is_some() => match Self::remote_bridge_for_locked(&mut s, id, target) {
                    Some(b) => Some(b),
                    None => {
                        self.prepare_remote_bridge_async(target.clone());
                        None
                    }
                },
                _ => None,
            };
            let bridge = match &run.remote {
                Some(_) => remote_bridge.as_ref().map(|(b, _, _)| b.clone()),
                None => local_bridge,
            };
            let app_contexts = Self::take_mcp_app_contexts_locked(&mut s, id);
            let codex_app_server = run.provider == RunProvider::Codex
                && (run.remote.is_some() || driver::probe(RunProvider::Codex, &executable) != Some(false));
            let (agent_prompt, mcp_app_contexts) = if codex_app_server {
                (prompt.clone(), app_contexts)
            } else {
                (format!("{}{}", super::mcp_apps::context_preamble(&app_contexts), prompt), vec![])
            };
            let input = CommandInput {
                provider: run.provider,
                executable: executable.clone(),
                prompt: agent_prompt,
                model: run.model.clone(),
                mode: run.mode,
                permission: run.permission,
                instructions: run.instructions.clone(),
                working_directory: run.working_directory.clone(),
                additional_directories: if run.remote.is_some() {
                    vec![]
                } else {
                    super::session_projects::SessionProjects::existing(&run.extra_projects)
                },
                resume_session_id,
                fork_session,
                resume_at,
                pending_rollback: codex_rollback,
                account_environment,
                run_id: id.to_string(),
                profile_id: run.profile_id.clone(),
                bridge,
                effort: run.effort.clone(),
                tool_search,
                tuning,
                omit_agent_credits: super::token_savings::omit_agent_credits(),
                custom_agent: if run.provider == RunProvider::Acp {
                    super::custom_agents::CustomAgents::agent_for(&run.profile_id)
                } else {
                    None
                },
                mcp_app_contexts,
            };
            if show_prompt {
                s.idle_compacting.remove(&id);
                Self::append(&mut s, id, RunEvent::new(EventKind::User, prompt.clone()), &mut out);
            }
            match driver::plan(&input) {
                Ok(planned) => {
                    if let Some(note) = planned.note {
                        if !s.events.get(&id).is_some_and(|l| l.iter().any(|e| e.text == note)) {
                            Self::append(&mut s, id, RunEvent::new(EventKind::System, note), &mut out);
                        }
                    }
                    // Codex over `codex exec`: cannot roll back its conversation and Nook cannot trust its turn count.
                    if run.provider == RunProvider::Codex && planned.driver.is_none() {
                        Self::mark_conversation_inexact(&mut s, id);
                        if run.pending_rollback.is_some() {
                            Self::update(&mut s, id, |r| r.pending_rollback = None);
                            let reason = tr(
                                "Codex draait via codex exec, dat zijn gesprek niet kan terugzetten.",
                                "Codex runs through codex exec, which cannot roll back its conversation.",
                            );
                            Self::append(
                                &mut s,
                                id,
                                RunEvent::new(
                                    EventKind::Error,
                                    trf(
                                        "Het gesprek van de agent kon niet worden teruggezet: {reason}",
                                        "The agent's conversation could not be rolled back: {reason}",
                                        &[("reason", &reason)],
                                    ),
                                ),
                                &mut out,
                            );
                        }
                    }
                    let mut spec = planned.spec;
                    spec.arguments.extend(self.resolve_account_arguments(&run.profile_id));
                    // On another machine: the same agent through ssh, under that machine's own login of the agent. No
                    // telemetry receiver there: an endpoint on this computer is usually not reachable from it.
                    let spec = match &run.remote {
                        Some(target) => {
                            let (forward, token) = remote_bridge.map(|(_, f, t)| (f, Some(t))).unwrap_or_else(|| (Vec::new(), None));
                            super::remote::wrap_with_bridge(spec, target, &executable, &Default::default(), &forward, token)
                        }
                        None => command::apply_telemetry(run.provider, &telemetry, spec),
                    };
                    (spec, planned.driver, used_claude_rollback)
                }
                Err(message) => {
                    if let Some(run) = s.runs.iter_mut().find(|r| r.id == id) {
                        if !run.status.is_active() {
                            run.move_to(RunStatus::Preparing, None, Utc::now());
                        }
                        run.move_to(RunStatus::Failed, Some(message.clone()), Utc::now());
                    }
                    s.dirty_runs = true;
                    Self::append(&mut s, id, RunEvent::new(EventKind::Error, message), &mut out);
                    drop(s);
                    out.push(ManagerEvent::Changed);
                    self.emit(out);
                    self.start_waiting_turns();
                    return;
                }
            }
        };
        let mut base: BTreeMap<String, String> = std::env::vars().collect();
        for key in turn_driver.as_ref().map(|d| d.removed_environment()).unwrap_or_default() {
            base.remove(*key);
        }
        let env = command::environment(&base, &spec.executable, &spec.extra_environment);
        let mut cmd = tokio::process::Command::new(&spec.executable);
        cmd.args(&spec.arguments)
            .current_dir(&spec.working_directory)
            .env_clear()
            .envs(&env)
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .stdin(if spec.keeps_input_open { std::process::Stdio::piped() } else { std::process::Stdio::null() });
        #[cfg(windows)]
        {
            cmd.creation_flags(0x0800_0000);
        }
        let _guard = self.runtime.enter();
        let spawned = cmd.spawn();
        let mut child = match spawned {
            Ok(c) => c,
            Err(e) => {
                let message = trf("De agent starten lukte niet: {e}", "Could not start the agent: {e}", &[("e", &e)]);
                let mut s = self.lock();
                if let Some(run) = s.runs.iter_mut().find(|r| r.id == id) {
                    if !run.status.is_active() {
                        run.move_to(RunStatus::Preparing, None, Utc::now());
                    }
                    run.move_to(RunStatus::Failed, Some(message.clone()), Utc::now());
                }
                s.dirty_runs = true;
                Self::append(&mut s, id, RunEvent::new(EventKind::Error, message), &mut out);
                drop(s);
                out.push(ManagerEvent::Changed);
                self.emit(out);
                self.start_waiting_turns();
                return;
            }
        };
        let pid = child.id();
        if let Some(p) = pid {
            super::dev_stop::note_agent(p);
        }
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let stdin = child.stdin.take();
        let (tx, mut rx) = mpsc::unbounded_channel::<Input>();
        let (kill_tx, kill_rx) = tokio::sync::oneshot::channel::<()>();
        let generation = {
            let mut s = self.lock();
            s.generation += 1;
            let generation = s.generation;
            s.processes.insert(
                id,
                Proc {
                    generation,
                    pid,
                    input: (spec.keeps_input_open && !spec.closes_input_after_start).then(|| tx.clone()),
                    kill: Some(kill_tx),
                    driver: turn_driver.take(),
                },
            );
            s.fork_next.remove(&id);
            s.turns.insert(id, TurnState { started: Some(Utc::now()), ..Default::default() });
            let now = Utc::now();
            let mut is_claude = false;
            if let Some(run) = s.runs.iter_mut().find(|r| r.id == id) {
                if matches!(run.status, RunStatus::Completed | RunStatus::Failed | RunStatus::Stopped) {
                    run.move_to(RunStatus::Preparing, None, now);
                }
                run.move_to(RunStatus::Running, None, now);
                run.turn_started_at = Some(now);
                crate::services::nook_telemetry::shared().turn_started(id, &run.usage, now);
                // A finished task list goes with the work it was for; an unfinished one stays until the agent writes anew.
                if run.tasks.as_ref().is_some_and(|t| {
                    t.iter().all(|x| matches!(x.status, super::tasks::StepStatus::Done | super::tasks::StepStatus::Cancelled))
                }) {
                    run.tasks = None;
                }
                if used_claude_rollback {
                    run.pending_rollback = None;
                }
                is_claude = run.provider == RunProvider::Claude;
                let (project, agent) = (run.project_name(), run.provider.display_name());
                self.recap.note(|r, now| r.prompt(&format!("run-{id}"), &project, agent, now));
            }
            if is_claude {
                Self::note_conversation_turn(&mut s, id, None);
            }
            s.dirty_runs = true;
            let mut launch = RunEvent::new(EventKind::System, spec.display_command());
            launch.tool = Some("launch".into());
            Self::append(&mut s, id, launch, &mut out);
            generation
        };
        out.push(ManagerEvent::Changed);
        self.emit(out);

        // "Keep agent traffic": what goes in and out of this process, when it is on.
        let traffic = super::traffic::Recorder::open(&id.to_string(), pid).map(Arc::new);
        // Schrijven naar stdin: eerst de eerste regels, dan wat Nook later stuurt (antwoorden, onderbreken).
        if let Some(mut stdin) = stdin {
            let secret = spec.secret_input.clone();
            let initial = spec.initial_input.clone();
            let close_after = spec.closes_input_after_start;
            let traffic = traffic.clone();
            self.runtime.spawn(async move {
                // The remote bridge token goes first and never enters the traffic recorder.
                if let Some(line) = secret {
                    if stdin.write_all(line.as_bytes()).await.is_err() || stdin.flush().await.is_err() {
                        return;
                    }
                }
                for line in initial {
                    if let Some(t) = &traffic {
                        t.line(true, &line);
                    }
                    if stdin.write_all(line.as_bytes()).await.is_err() {
                        return;
                    }
                }
                let _ = stdin.flush().await;
                if close_after {
                    return;
                }
                while let Some(msg) = rx.recv().await {
                    match msg {
                        Input::Line(l) => {
                            if let Some(t) = &traffic {
                                t.line(true, &l);
                            }
                            if stdin.write_all(l.as_bytes()).await.is_err() || stdin.flush().await.is_err() {
                                return;
                            }
                        }
                        Input::Close => return,
                    }
                }
            });
        }
        let tail = Arc::new(Mutex::new(String::new()));
        if let Some(mut err) = stderr {
            let tail = tail.clone();
            self.runtime.spawn(async move {
                let mut buf = [0u8; 4096];
                while let Ok(n) = err.read(&mut buf).await {
                    if n == 0 {
                        break;
                    }
                    let mut t = tail.lock().unwrap_or_else(|e| e.into_inner());
                    t.push_str(&String::from_utf8_lossy(&buf[..n]));
                    if t.len() > 8_192 {
                        let cut = t.len() - 8_192;
                        let cut = (cut..t.len()).find(|i| t.is_char_boundary(*i)).unwrap_or(t.len());
                        t.drain(..cut);
                    }
                }
            });
        }
        let manager = self.clone();
        let reader = stdout.map(|out| {
            let manager = manager.clone();
            let traffic = traffic.clone();
            self.runtime.spawn(async move {
                let mut lines = BufReader::new(out).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if let Some(t) = &traffic {
                        t.line(false, &line);
                    }
                    let line = line.trim().to_string();
                    if !line.is_empty() {
                        manager.handle_line(id, generation, &line);
                    }
                }
            })
        });
        self.runtime.spawn(async move {
            let status = tokio::select! {
                status = child.wait() => status.ok(),
                _ = kill_rx => {
                    let _ = child.start_kill();
                    child.wait().await.ok()
                }
            };
            if let Some(r) = reader {
                let _ = tokio::time::timeout(Duration::from_millis(500), r).await;
            }
            let code = status.and_then(|s| s.code()).unwrap_or(-1);
            let stderr = tail.lock().unwrap_or_else(|e| e.into_inner()).clone();
            manager.process_exited(id, generation, code, &stderr);
        });
    }

    // MARK: Uitvoer van de agent

    fn handle_line(self: &Arc<Self>, id: Uuid, generation: u64, line: &str) {
        let mut out = Out::default();
        let mut finished = false;
        let mut close_input = false;
        let tools: Vec<String> = {
            let mut s = self.lock();
            if s.processes.get(&id).map(|p| p.generation) != Some(generation) {
                return;
            }
            let before = s.events.get(&id).map_or(0, Vec::len);
            let Some(provider) = s.runs.iter().find(|r| r.id == id).map(|r| r.provider) else { return };
            let stepped = s.processes.get_mut(&id).and_then(|p| p.driver.as_mut()).map(|d| d.receive(line));
            let driven = stepped.is_some();
            if let Some(step) = stepped {
                if let Some(input) = s.processes.get(&id).and_then(|p| p.input.clone()) {
                    for reply in step.replies {
                        let _ = input.send(Input::Line(reply));
                    }
                }
                for event in step.events {
                    match event {
                        driver::DriverEvent::Claude(event) => {
                            let (done, close) = Self::handle_claude(&mut s, id, event, &mut out);
                            finished |= done;
                            close_input |= close;
                        }
                        driver::DriverEvent::FileChange { path, kind } => Self::record_file_change(&mut s, id, &path, &kind, &mut out),
                        driver::DriverEvent::System(text) => Self::append(&mut s, id, RunEvent::new(EventKind::System, text), &mut out),
                        driver::DriverEvent::Commands(list) => {
                            s.commands.insert(id, list);
                        }
                        driver::DriverEvent::Tasks(steps) => Self::update(&mut s, id, |r| r.tasks = Some(steps)),
                        driver::DriverEvent::UserMessageRead(text) => Self::steer_read(&mut s, id, &text, &mut out),
                        driver::DriverEvent::TurnStarted(turn_id) => Self::note_conversation_turn(&mut s, id, turn_id.as_deref()),
                        driver::DriverEvent::RollbackApplied => Self::update(&mut s, id, |r| r.pending_rollback = None),
                        driver::DriverEvent::RollbackFailed(reason) => {
                            Self::update(&mut s, id, |r| r.pending_rollback = None);
                            Self::mark_conversation_inexact(&mut s, id);
                            Self::append(
                                &mut s,
                                id,
                                RunEvent::new(
                                    EventKind::Error,
                                    trf(
                                        "Het gesprek van de agent kon niet worden teruggezet: {reason}",
                                        "The agent's conversation could not be rolled back: {reason}",
                                        &[("reason", &reason)],
                                    ),
                                ),
                                &mut out,
                            );
                        }
                        driver::DriverEvent::ConnectorsNeedingSignIn(names) => {
                            Self::note_connectors_needing_sign_in_locked(&mut s, id, names, &mut out);
                        }
                        driver::DriverEvent::ControlReply { request_id, response, error } => {
                            if let Some(tx) = s.control_replies.remove(&request_id) {
                                let _ = tx.send((response, error));
                            }
                        }
                        driver::DriverEvent::ToolOutput { id: call, output } => {
                            if let Some(event) = s.turns.get(&id).and_then(|t| t.tool_events.get(&call)).copied() {
                                Self::mutate(&mut s, id, event, &mut out, |e| {
                                    e.output = Some(RunEvent::clip(&output));
                                });
                            }
                        }
                        driver::DriverEvent::McpApp { call_id, server, tool, arguments, result, resource_uri } => {
                            let manager = self.clone();
                            self.runtime.spawn(async move {
                                manager.capture_mcp_app(id, call_id, server, tool, arguments, result, resource_uri).await;
                            });
                        }
                        driver::DriverEvent::ScheduleSettle => {
                            let manager = self.clone();
                            self.runtime.spawn(async move {
                                tokio::time::sleep(Duration::from_secs(3)).await;
                                manager.handle_driver_settle(id, generation);
                            });
                        }
                    }
                }
            }
            match provider {
                _ if driven => {}
                RunProvider::Claude => {
                    for event in parsers::parse_claude(line) {
                        let (done, close) = Self::handle_claude(&mut s, id, event, &mut out);
                        finished |= done;
                        close_input |= close;
                    }
                }
                RunProvider::Codex => {
                    for event in parsers::parse_codex(line) {
                        finished |= Self::handle_codex(&mut s, id, event, &mut out);
                    }
                }
                _ => {
                    for event in parsers::parse_gemini(line) {
                        finished |= Self::handle_gemini(&mut s, id, event, &mut out);
                    }
                }
            }
            if close_input {
                // Beurt klaar: Claude Code sluit af als zijn invoer dicht gaat.
                if let Some(p) = s.processes.get(&id) {
                    if let Some(input) = &p.input {
                        let _ = input.send(Input::Close);
                    }
                }
                // A server that stays up after its input closed is ended after a moment, so the next turn can start.
                if driven {
                    let manager = self.clone();
                    self.runtime.spawn(async move {
                        tokio::time::sleep(Duration::from_secs(3)).await;
                        if manager.same_process(id, generation) {
                            manager.force_kill(id);
                        }
                    });
                }
            }
            // Elke nieuwe tool-regel in de tijdlijn is een tool die de agent gebruikte.
            let events = s.events.get(&id).map(Vec::as_slice).unwrap_or_default();
            events[before.min(events.len())..].iter().filter(|e| e.kind == EventKind::Tool).filter_map(|e| e.tool.clone()).collect()
        };
        for tool in tools {
            self.recap.note(|r, now| r.tool_use(&tool, now));
        }
        self.emit(out);
        if finished {
            self.turn_did_finish(id);
        }
    }

    fn handle_driver_settle(self: &Arc<Self>, id: Uuid, generation: u64) {
        let mut out = Out::default();
        let mut finished = false;
        let mut close_input = false;
        {
            let mut s = self.lock();
            if s.processes.get(&id).map(|p| p.generation) != Some(generation) {
                return;
            }
            let Some(step) = s.processes.get_mut(&id).and_then(|p| p.driver.as_mut()).map(|d| d.settle()) else {
                return;
            };
            if step.events.is_empty() && step.replies.is_empty() {
                return;
            }
            if let Some(input) = s.processes.get(&id).and_then(|p| p.input.clone()) {
                for reply in step.replies {
                    let _ = input.send(Input::Line(reply));
                }
            }
            for event in step.events {
                if let driver::DriverEvent::Claude(event) = event {
                    let (done, close) = Self::handle_claude(&mut s, id, event, &mut out);
                    finished |= done;
                    close_input |= close;
                }
            }
            if close_input {
                if let Some(input) = s.processes.get(&id).and_then(|p| p.input.as_ref()) {
                    let _ = input.send(Input::Close);
                }
                let manager = self.clone();
                self.runtime.spawn(async move {
                    tokio::time::sleep(Duration::from_secs(3)).await;
                    if manager.same_process(id, generation) {
                        manager.force_kill(id);
                    }
                });
            }
        }
        self.emit(out);
        if finished {
            self.turn_did_finish(id);
        }
    }

    fn update(s: &mut Inner, id: Uuid, change: impl FnOnce(&mut WorkspaceRun)) {
        if let Some(run) = s.runs.iter_mut().find(|r| r.id == id) {
            change(run);
            s.dirty_runs = true;
        }
    }

    fn append(s: &mut Inner, id: Uuid, event: RunEvent, out: &mut Out) {
        let notable = !(event.kind == EventKind::System && event.tool.as_deref() == Some("launch"));
        Self::note_setup_event(s, id, &event, out);
        let list = s.events.entry(id).or_default();
        list.push(event);
        // Only the last EVENT_LIMIT events are ever saved; trimming in batches keeps a long session from growing
        // without bound in memory, without shifting the list on every event.
        if list.len() > 2 * EVENT_LIMIT {
            list.drain(..list.len() - EVENT_LIMIT);
        }
        s.dirty_events.insert(id);
        if notable {
            if let Some(run) = s.runs.iter_mut().find(|r| r.id == id) {
                run.updated_at = Utc::now();
                s.dirty_runs = true;
            }
        }
        out.push(ManagerEvent::Timeline(id));
    }

    fn mutate(s: &mut Inner, id: Uuid, event_id: Uuid, out: &mut Out, change: impl FnOnce(&mut RunEvent)) {
        if let Some(e) = s.events.get_mut(&id).and_then(|l| l.iter_mut().rev().find(|e| e.id == event_id)) {
            change(e);
            s.dirty_events.insert(id);
            out.push(ManagerEvent::Timeline(id));
        }
    }

    fn finish_live_text(s: &mut Inner, id: Uuid) {
        let Some(live) = s.turns.get_mut(&id).and_then(|t| t.live_text.take()) else { return };
        if let Some(e) = s.events.get_mut(&id).and_then(|l| l.iter_mut().rev().find(|e| e.id == live)) {
            e.state = Some(EventState::Done);
            s.dirty_events.insert(id);
        }
    }

    /// Sluit het denkblok dat binnenkwam; het wacht dan op zijn volledige kopie.
    fn close_thinking(s: &mut Inner, id: Uuid, out: &mut Out) {
        let Some(turn) = s.turns.get_mut(&id) else { return };
        if !turn.thinking_open {
            return;
        }
        turn.thinking_open = false;
        let live = turn.live_thinking.take();
        turn.streamed_thinking.push(live);
        if let Some(l) = live {
            Self::mutate(s, id, l, out, |e| e.state = Some(EventState::Done));
        }
    }

    fn record_file_change(s: &mut Inner, id: Uuid, path: &str, kind: &str, out: &mut Out) {
        let base = s.runs.iter().find(|r| r.id == id).map(|r| r.working_directory.clone()).unwrap_or_default();
        let shown = path.strip_prefix(&format!("{base}/")).or_else(|| path.strip_prefix(&format!("{base}\\"))).unwrap_or(path).to_string();
        let mut e = RunEvent::new(EventKind::FileChange, shown).with_tool(kind).with_detail(path);
        e.state = None;
        Self::append(s, id, e, out);
        Self::update(s, id, |r| {
            r.last_change_at = Some(Utc::now());
            let known = r.all_other_projects();
            if let Some(next) = super::session_projects::SessionProjects::adding(path, &base, &known) {
                if let Some(added) = next.last() {
                    r.other_projects.push(added.clone());
                }
            }
        });
    }

    fn tool_event(s: &mut Inner, id: Uuid, call: &str, name: &str, input: &Value, nested: bool, out: &mut Out) {
        Self::finish_live_text(s, id);
        let summary = tool_summary::describe(name, input);
        let text = if nested { format!("↳ {summary}") } else { summary };
        let e = RunEvent::new(EventKind::Tool, text)
            .with_tool(name)
            .with_call(call)
            .with_detail(tool_summary::json(input))
            .with_state(EventState::Running);
        if let Some(t) = s.turns.get_mut(&id) {
            t.tool_events.insert(call.into(), e.id);
            t.tool_names.insert(call.into(), name.into());
            t.tool_inputs.insert(call.into(), input.clone());
        }
        Self::append(s, id, e, out);
    }

    fn tool_result(s: &mut Inner, id: Uuid, call: &str, output: &str, is_error: bool, out: &mut Out) {
        let event = s.turns.get(&id).and_then(|t| t.tool_events.get(call)).copied();
        if let Some(event) = event {
            Self::mutate(s, id, event, out, |e| {
                e.output = Some(RunEvent::clip(output));
                e.state = Some(if is_error { EventState::Failed } else { EventState::Done });
            });
        }
        if !is_error {
            let (name, input) = {
                let t = s.turns.get(&id);
                (t.and_then(|t| t.tool_names.get(call).cloned()), t.and_then(|t| t.tool_inputs.get(call).cloned()))
            };
            if let (Some(name), Some(input)) = (name, input) {
                for (path, kind) in tool_summary::file_changes(&name, &input) {
                    Self::record_file_change(s, id, &path, &kind, out);
                }
            }
        }
    }

    /// Geeft (beurt klaar, invoer sluiten).
    fn handle_claude(s: &mut Inner, id: Uuid, event: ClaudeEvent, out: &mut Out) -> (bool, bool) {
        match event {
            ClaudeEvent::Initialized { session_id, model } => Self::update(s, id, |r| {
                r.provider_session_id = Some(session_id.clone());
                if let Some(m) = model.filter(|m| !m.is_empty()) {
                    r.resolved_model = Some(m);
                }
                let mut log = r.conversation.take().unwrap_or_else(|| ConversationLog::new(None, r.provider));
                log.note_session(&session_id, r.provider);
                r.conversation = Some(log);
            }),
            ClaudeEvent::TextDelta(text) => {
                let live = s.turns.get(&id).and_then(|t| t.live_text);
                match live {
                    Some(l) => Self::mutate(s, id, l, out, |e| e.text.push_str(&text)),
                    None => {
                        let e = RunEvent::new(EventKind::Assistant, text).with_state(EventState::Running);
                        if let Some(t) = s.turns.get_mut(&id) {
                            t.live_text = Some(e.id);
                        }
                        Self::append(s, id, e, out);
                    }
                }
            }
            ClaudeEvent::Text(text) => {
                let live = s.turns.get_mut(&id).and_then(|t| t.live_text.take());
                match live {
                    Some(l) => Self::mutate(s, id, l, out, |e| {
                        e.text = text;
                        e.state = Some(EventState::Done);
                    }),
                    None => Self::append(s, id, RunEvent::new(EventKind::Assistant, text).with_state(EventState::Done), out),
                }
            }
            ClaudeEvent::ThinkingDelta { text, starts } => {
                if starts {
                    Self::close_thinking(s, id, out);
                    if let Some(t) = s.turns.get_mut(&id) {
                        t.thinking_open = true;
                    }
                }
                if text.is_empty() {
                    return (false, false);
                }
                let live = s.turns.get(&id).and_then(|t| t.live_thinking);
                match live {
                    Some(l) => Self::mutate(s, id, l, out, |e| e.text.push_str(&text)),
                    None => {
                        let e = RunEvent::new(EventKind::Thinking, text).with_state(EventState::Running);
                        if let Some(t) = s.turns.get_mut(&id) {
                            t.live_thinking = Some(e.id);
                        }
                        Self::append(s, id, e, out);
                    }
                }
            }
            ClaudeEvent::BlockStopped => Self::close_thinking(s, id, out),
            ClaudeEvent::Thinking(text) => {
                Self::close_thinking(s, id, out);
                // De volledige kopie van een blok dat binnenkwam: houd de tekst, tenzij deze meer zegt.
                let streamed = s.turns.get_mut(&id).filter(|t| !t.streamed_thinking.is_empty()).map(|t| t.streamed_thinking.remove(0));
                if let Some(Some(event)) = streamed {
                    if !text.is_empty() {
                        Self::mutate(s, id, event, out, |e| e.text = text);
                    }
                    return (false, false);
                }
                if !text.is_empty() {
                    Self::append(s, id, RunEvent::new(EventKind::Thinking, text), out);
                }
            }
            ClaudeEvent::ToolUse { id: call, name, input, nested } => {
                // The agent's own task list (TodoWrite and its likes): the Tasks strip follows it.
                if !nested && super::tasks::is_todo_tool(&name) {
                    if let Some(steps) = super::tasks::claude(&input) {
                        Self::update(s, id, |r| r.tasks = Some(steps));
                    }
                }
                Self::tool_event(s, id, &call, &name, &input, nested, out)
            }
            ClaudeEvent::ToolResult { id: call, output, is_error } => Self::tool_result(s, id, &call, &output, is_error, out),
            ClaudeEvent::RequestStarted { cache_ttl } => {
                if let Some(t) = s.turns.get_mut(&id) {
                    t.last_request_at = Some(Utc::now());
                    if let Some(ttl) = cache_ttl {
                        t.cache_ttl = Some(ttl as f64);
                    }
                }
            }
            ClaudeEvent::Usage { message_id, tokens, model } => {
                if let Some(t) = s.turns.get_mut(&id) {
                    t.message_usage.insert(message_id, tokens);
                    t.last_context = Some(tokens.context() + tokens.output);
                    if let Some(ttl) = tokens.cache_ttl {
                        t.cache_ttl = Some(ttl as f64);
                    }
                    if t.last_request_at.is_none() {
                        t.last_request_at = Some(Utc::now());
                    }
                }
                if let Some(m) = model.filter(|m| !m.is_empty()) {
                    if s.runs.iter().find(|r| r.id == id).is_some_and(|r| r.resolved_model.is_none()) {
                        Self::update(s, id, |r| r.resolved_model = Some(m));
                    }
                }
            }
            ClaudeEvent::PermissionRequest { request_id, tool, input, suggestions, .. } => {
                Self::finish_live_text(s, id);
                // Een vraag wordt beantwoord, niet goedgekeurd: de antwoorden gaan terug als invoer van de tool.
                if tool == "AskUserQuestion" {
                    if let Some(items) = question_items(&input) {
                        let q = PendingQuestion { id: request_id.clone(), run_id: id, items, input, created: Utc::now(), restored: false };
                        s.questions.entry(id).or_default().push(q.clone());
                        Self::sync_waiting(s, id);
                        Self::update(s, id, |r| {
                            r.move_to(RunStatus::WaitingApproval, None, Utc::now());
                        });
                        let mut e = RunEvent::new(EventKind::Approval, tr("Wacht op je antwoord…", "Waiting for your answer…"))
                            .with_tool(tool)
                            .with_call(&request_id)
                            .with_state(EventState::Pending);
                        e.detail = Some(q.items.iter().map(|i| i.question.clone()).collect::<Vec<_>>().join("\n"));
                        Self::append(s, id, e, out);
                        if let Some(run) = s.runs.iter().find(|r| r.id == id) {
                            out.push(ManagerEvent::Question(Self::question_view(run, &q)));
                        }
                        out.push(ManagerEvent::Changed);
                        return (false, false);
                    }
                }
                // In Plan-modus wordt het plan een kaart; Claude Code wacht op jouw woord in plaats van de plan-modus te verlaten.
                if tool == "ExitPlanMode" && s.runs.iter().find(|r| r.id == id).is_some_and(|r| r.mode == ExecutionMode::Plan) {
                    let plan = input.get("plan").and_then(Value::as_str).unwrap_or("").trim().to_string();
                    if !plan.is_empty() {
                        Self::append(s, id, RunEvent::new(EventKind::Assistant, plan).with_tool("plan").with_state(EventState::Done), out);
                    }
                    if let Some(p) = s.processes.get(&id).and_then(|p| p.input.clone()) {
                        let _ = p.send(Input::Line(parsers::claude_permission_response(
                            &request_id,
                            false,
                            &input,
                            None,
                            "The client captured your proposed plan. Stop here and wait for the user's feedback or implementation request in a later turn.",
                        )));
                    }
                    return (false, false);
                }
                let summary = tool_summary::describe(&tool, &input);
                let e = RunEvent::new(EventKind::Approval, summary.clone())
                    .with_tool(&tool)
                    .with_call(&request_id)
                    .with_detail(tool_summary::json(&input))
                    .with_state(EventState::Pending);
                let pending = PendingPermission {
                    id: request_id,
                    run_id: id,
                    tool,
                    summary,
                    input,
                    suggestions,
                    event_id: e.id,
                    created: Utc::now(),
                };
                Self::append(s, id, e, out);
                s.approvals.entry(id).or_default().push(pending.clone());
                Self::update(s, id, |r| {
                    r.move_to(RunStatus::WaitingApproval, None, Utc::now());
                });
                if let Some(run) = s.runs.iter().find(|r| r.id == id) {
                    out.push(ManagerEvent::Approval(Self::approval_view(run, &pending)));
                }
                out.push(ManagerEvent::Changed);
            }
            ClaudeEvent::Result(result) => {
                Self::finish_live_text(s, id);
                // Een bijsturend bericht kapte dit stuk af: de beurt gaat door met het nieuwe bericht.
                let stopping = s.turns.get(&id).is_some_and(|t| t.stopping);
                if s.turns.get(&id).is_some_and(|t| t.steered) && !stopping && result.ended_by_steer() {
                    if let Some(t) = s.turns.get_mut(&id) {
                        t.steered_usage.push(result.usage.clone());
                        t.streamed_thinking.clear();
                    }
                    Self::close_thinking(s, id, out);
                    return (false, false);
                }
                Self::close_thinking(s, id, out);
                let mut usage = result.usage.clone();
                let turn = s.turns.get(&id);
                // Meldde het einde van de beurt geen tokens, dan de som van de losse berichten.
                if usage.input_tokens.unwrap_or(0) + usage.output_tokens.unwrap_or(0) == 0 {
                    if let Some(m) = turn.map(|t| &t.message_usage).filter(|m| !m.is_empty()) {
                        usage.input_tokens = Some(m.values().map(|t| t.input).sum());
                        usage.output_tokens = Some(m.values().map(|t| t.output).sum());
                        usage.cache_read_tokens = Some(m.values().map(|t| t.cache_read).sum());
                        usage.cache_write_tokens = Some(m.values().map(|t| t.cache_write).sum());
                    }
                }
                usage.context_tokens = usage.context_tokens.or_else(|| turn.and_then(|t| t.last_context));
                if usage.duration_seconds.is_none() {
                    if let Some(started) = turn.and_then(|t| t.started) {
                        usage.duration_seconds = Some((Utc::now() - started).num_milliseconds() as f64 / 1000.0);
                    }
                }
                let steered: Vec<TurnUsage> = turn.map(|t| t.steered_usage.clone()).unwrap_or_default();
                let cache_inputs = turn.map(|t| (t.last_request_at, t.cache_ttl, t.compacted));
                // Gestopt op een gebruikslimiet: onthoud wanneer hij vrijkomt, voor "Hervat bij reset".
                if !stopping {
                    let windows = turn.map(|t| t.limit_windows.clone()).unwrap_or_default();
                    let evidence = limits::FailureEvidence {
                        result_subtype: Some(result.subtype.clone()),
                        terminal_reason: result.terminal_reason.clone(),
                        api_error_status: result.api_error_status,
                        is_error: result.is_error,
                        rate_limit_rejected: !windows.is_empty(),
                        rate_limit_resets: windows,
                        message_text: Some(result.text.clone()),
                        ..Default::default()
                    };
                    if let limits::FailureClass::UsageLimit(reset) = limits::classify(&evidence) {
                        if result.is_error {
                            s.limited.insert(id, reset);
                        }
                    }
                }
                if let Some(t) = s.turns.get_mut(&id) {
                    t.finished = true;
                }
                let failed = result.is_error && !stopping;
                Self::update(s, id, |r| {
                    for seg in &steered {
                        r.usage.add(seg);
                    }
                    r.usage.add(&usage);
                    if let Some((last_request_at, cache_ttl, compacted)) = cache_inputs {
                        if let Some(window) =
                            super::token_savings::PromptCache::window_after(last_request_at, cache_ttl, r.prompt_cache.as_ref(), compacted)
                        {
                            r.prompt_cache = Some(window);
                        }
                    }
                    if let Some(session) = &result.session_id {
                        r.provider_session_id = Some(session.clone());
                        r.conversation.get_or_insert_with(|| ConversationLog::new(None, r.provider)).note_session(session, r.provider);
                    }
                    let now = Utc::now();
                    if stopping {
                        r.move_to(RunStatus::Stopped, None, now);
                    } else if result.is_error {
                        let detail = if result.text.is_empty() { result.subtype.clone() } else { result.text.clone() };
                        r.move_to(RunStatus::Failed, Some(detail), now);
                    } else {
                        r.move_to(RunStatus::Completed, None, now);
                    }
                });
                if failed {
                    let text = if result.text.is_empty() {
                        trf(
                            "De agent stopte met een fout ({reason}).",
                            "The agent stopped with an error ({reason}).",
                            &[("reason", &result.subtype)],
                        )
                    } else {
                        result.text.clone()
                    };
                    Self::append(s, id, RunEvent::new(EventKind::Error, text), out);
                }
                Self::append(
                    s,
                    id,
                    RunEvent::new(EventKind::Result, result_line(&usage, result.permission_denials)).with_state(if failed {
                        EventState::Failed
                    } else {
                        EventState::Done
                    }),
                    out,
                );
                Self::expire_approvals(s, id, out);
                Self::drop_questions(s, id, out);
                out.push(ManagerEvent::Changed);
                return (true, true);
            }
            ClaudeEvent::Notice(text) => {
                if text == "compact" {
                    Self::compaction_finished(s, id, out);
                }
            }
            ClaudeEvent::CompactionStarted => Self::compaction_started(s, id, out),
            ClaudeEvent::CompactionFailed(reason) => Self::compaction_failed(s, id, reason.as_deref(), out),
            ClaudeEvent::Goal(goal) => {
                let normalized = super::context_usage::normalize_goal(goal.as_deref());
                Self::update(s, id, |r| r.goal = normalized);
                out.push(ManagerEvent::Changed);
            }
            ClaudeEvent::RateLimits(info) => {
                if let Some(event) = limits::claude_event(&info) {
                    Self::note_claude_limit(s, id, event, out);
                }
            }
            ClaudeEvent::ChainEntry(uuid) => Self::note_conversation_head(s, id, &uuid),
            ClaudeEvent::ConnectorsNeedingSignIn(names) => {
                Self::note_connectors_needing_sign_in_locked(s, id, names, out);
            }
            ClaudeEvent::ControlReply { request_id, response, error } => {
                if let Some(tx) = s.control_replies.remove(&request_id) {
                    let _ = tx.send((response, error));
                }
            }
        }
        (false, false)
    }

    /// Marks compaction as actively running on the session and appends one live compaction timeline row (`CompactionProgress.start`).
    fn compaction_started(s: &mut Inner, id: Uuid, out: &mut Out) {
        let already = s.events.get(&id).and_then(|e| super::context_usage::running_compaction_id(e)).is_some();
        Self::update(s, id, |r| r.compacting = true);
        if !already {
            let text = tr(
                "De agent heeft het gesprek samengevat om ruimte te maken in de context.",
                "The agent summarized the conversation to make room in the context.",
            );
            Self::append(
                s,
                id,
                RunEvent::new(EventKind::System, text).with_tool(super::context_usage::COMPACTION_TOOL).with_state(EventState::Running),
                out,
            );
        }
        out.push(ManagerEvent::Changed);
    }

    /// Completes a running compaction (or records a done compaction row without duplicating consecutive ones) and clears
    /// stale pre-compaction context usage (`WorkspaceManager+Compaction.swift`).
    fn compaction_finished(s: &mut Inner, id: Uuid, out: &mut Out) {
        if let Some(t) = s.turns.get_mut(&id) {
            t.last_context = None;
            t.compacted = true;
        }
        Self::update(s, id, |r| {
            r.compacting = false;
            r.usage.context_tokens = None;
        });
        let text = tr(
            "De agent heeft het gesprek samengevat om ruimte te maken in de context.",
            "The agent summarized the conversation to make room in the context.",
        );
        let running_id = s.events.get(&id).and_then(|e| super::context_usage::running_compaction_id(e));
        if let Some(event_id) = running_id {
            Self::mutate(s, id, event_id, out, |e| {
                e.kind = EventKind::System;
                e.text = text.into();
                e.state = Some(EventState::Done);
            });
        } else {
            let duplicate = s
                .events
                .get(&id)
                .and_then(|e| e.last())
                .is_some_and(|e| super::context_usage::is_compaction_event(e) && e.state == Some(EventState::Done));
            if !duplicate {
                Self::append(
                    s,
                    id,
                    RunEvent::new(EventKind::System, text).with_tool(super::context_usage::COMPACTION_TOOL).with_state(EventState::Done),
                    out,
                );
            }
        }
        out.push(ManagerEvent::Changed);
    }

    /// Turns any running compaction row into a failed error row and clears `compacting` (`CompactionProgress.fail`).
    fn compaction_failed(s: &mut Inner, id: Uuid, reason: Option<&str>, out: &mut Out) {
        Self::update(s, id, |r| r.compacting = false);
        let running_id = s.events.get(&id).and_then(|e| super::context_usage::running_compaction_id(e));
        if let Some(event_id) = running_id {
            let clean = reason.map(str::trim).filter(|m| !m.is_empty());
            let message = clean
                .map(str::to_string)
                .unwrap_or_else(|| tr("Samenvatten van het gesprek gestopt.", "Compacting the conversation stopped.").into());
            Self::mutate(s, id, event_id, out, |e| {
                e.kind = EventKind::Error;
                e.text = message;
                e.state = Some(EventState::Failed);
            });
        }
        out.push(ManagerEvent::Changed);
    }

    fn handle_codex(s: &mut Inner, id: Uuid, event: CodexEvent, out: &mut Out) -> bool {
        match event {
            CodexEvent::ThreadStarted(thread) => Self::update(s, id, |r| {
                r.provider_session_id = Some(thread.clone());
                let mut log = r.conversation.take().unwrap_or_else(|| ConversationLog::new(None, r.provider));
                log.note_session(&thread, r.provider);
                log.exact = false;
                r.conversation = Some(log);
            }),
            CodexEvent::Message(text) => Self::append(s, id, RunEvent::new(EventKind::Assistant, text).with_state(EventState::Done), out),
            CodexEvent::Reasoning(text) => Self::append(s, id, RunEvent::new(EventKind::Thinking, text), out),
            CodexEvent::CommandStarted { id: call, command } => {
                let e = RunEvent::new(EventKind::Tool, format!("shell · {}", tool_summary::one_line(&command, 120)))
                    .with_tool("shell")
                    .with_call(&call)
                    .with_detail(command)
                    .with_state(EventState::Running);
                if let Some(t) = s.turns.get_mut(&id) {
                    t.tool_events.insert(call, e.id);
                }
                Self::append(s, id, e, out);
            }
            CodexEvent::CommandFinished { id: call, command, output, exit_code } => {
                let failed = exit_code.unwrap_or(0) != 0;
                let state = if failed { EventState::Failed } else { EventState::Done };
                match s.turns.get(&id).and_then(|t| t.tool_events.get(&call)).copied() {
                    Some(e) => Self::mutate(s, id, e, out, |e| {
                        e.output = Some(RunEvent::clip(&output));
                        e.state = Some(state);
                    }),
                    None => {
                        let mut e = RunEvent::new(EventKind::Tool, format!("shell · {}", tool_summary::one_line(&command, 120)))
                            .with_tool("shell")
                            .with_call(&call)
                            .with_detail(command)
                            .with_state(state);
                        e.output = Some(RunEvent::clip(&output));
                        Self::append(s, id, e, out);
                    }
                }
            }
            CodexEvent::FileChanges { changes, .. } => {
                for c in changes {
                    Self::record_file_change(s, id, &c.path, &c.kind, out);
                }
            }
            CodexEvent::ToolCall { id: call, name, detail, finished, failed } => {
                match s.turns.get(&id).and_then(|t| t.tool_events.get(&call)).copied() {
                    Some(e) => {
                        if finished {
                            Self::mutate(s, id, e, out, |e| e.state = Some(if failed { EventState::Failed } else { EventState::Done }));
                        }
                    }
                    None => {
                        let text = if detail.is_empty() { name.clone() } else { format!("{name} · {detail}") };
                        let state = if finished {
                            if failed {
                                EventState::Failed
                            } else {
                                EventState::Done
                            }
                        } else {
                            EventState::Running
                        };
                        let e = RunEvent::new(EventKind::Tool, text).with_tool(name).with_call(&call).with_state(state);
                        if let Some(t) = s.turns.get_mut(&id) {
                            t.tool_events.insert(call, e.id);
                        }
                        Self::append(s, id, e, out);
                    }
                }
            }
            CodexEvent::TurnCompleted(mut usage) => {
                if let Some(started) = s.turns.get(&id).and_then(|t| t.started) {
                    usage.duration_seconds = Some((Utc::now() - started).num_milliseconds() as f64 / 1000.0);
                }
                let stopping = s.turns.get(&id).is_some_and(|t| t.stopping);
                if let Some(t) = s.turns.get_mut(&id) {
                    t.finished = true;
                }
                Self::update(s, id, |r| {
                    r.usage.add(&usage);
                    r.move_to(if stopping { RunStatus::Stopped } else { RunStatus::Completed }, None, Utc::now());
                });
                Self::append(s, id, RunEvent::new(EventKind::Result, result_line(&usage, 0)).with_state(EventState::Done), out);
                out.push(ManagerEvent::Changed);
                return true;
            }
            CodexEvent::Failed(message) => {
                if let Some(t) = s.turns.get_mut(&id) {
                    t.last_error = Some(message.clone());
                }
                Self::append(s, id, RunEvent::new(EventKind::Error, message), out);
            }
            CodexEvent::UsageLimited => {
                s.limited.insert(id, None);
            }
        }
        false
    }

    fn handle_gemini(s: &mut Inner, id: Uuid, event: GeminiEvent, out: &mut Out) -> bool {
        match event {
            GeminiEvent::Initialized { session_id, model } => Self::update(s, id, |r| {
                r.provider_session_id = Some(session_id);
                if let Some(m) = model.filter(|m| !m.is_empty()) {
                    r.resolved_model = Some(m);
                }
            }),
            GeminiEvent::Text { text, delta } => {
                let live = s.turns.get(&id).and_then(|t| t.live_text);
                match live {
                    Some(l) => Self::mutate(s, id, l, out, |e| if delta { e.text.push_str(&text) } else { e.text = text.clone() }),
                    None => {
                        let e = RunEvent::new(EventKind::Assistant, text).with_state(EventState::Running);
                        if let Some(t) = s.turns.get_mut(&id) {
                            t.live_text = Some(e.id);
                        }
                        Self::append(s, id, e, out);
                    }
                }
                if !delta {
                    Self::finish_live_text(s, id);
                }
            }
            GeminiEvent::ToolUse { id: call, name, input } => Self::tool_event(s, id, &call, &name, &input, false, out),
            GeminiEvent::ToolResult { id: call, output, is_error } => Self::tool_result(s, id, &call, &output, is_error, out),
            GeminiEvent::Warning(message) => Self::append(s, id, RunEvent::new(EventKind::System, message), out),
            GeminiEvent::Failed(message) => {
                if let Some(t) = s.turns.get_mut(&id) {
                    t.last_error = Some(message.clone());
                }
                Self::append(s, id, RunEvent::new(EventKind::Error, message), out);
            }
            GeminiEvent::Result { is_error, message, mut usage } => {
                Self::finish_live_text(s, id);
                if usage.duration_seconds.is_none() {
                    if let Some(started) = s.turns.get(&id).and_then(|t| t.started) {
                        usage.duration_seconds = Some((Utc::now() - started).num_milliseconds() as f64 / 1000.0);
                    }
                }
                let stopping = s.turns.get(&id).is_some_and(|t| t.stopping);
                if let Some(t) = s.turns.get_mut(&id) {
                    t.finished = true;
                }
                Self::update(s, id, |r| {
                    r.usage.add(&usage);
                    let now = Utc::now();
                    if stopping {
                        r.move_to(RunStatus::Stopped, None, now);
                    } else if is_error {
                        r.move_to(RunStatus::Failed, message.clone(), now);
                    } else {
                        r.move_to(RunStatus::Completed, None, now);
                    }
                });
                if is_error && !stopping {
                    Self::append(
                        s,
                        id,
                        RunEvent::new(
                            EventKind::Error,
                            message.unwrap_or_else(|| tr("De agent stopte met een fout.", "The agent stopped with an error.").into()),
                        ),
                        out,
                    );
                }
                Self::append(
                    s,
                    id,
                    RunEvent::new(EventKind::Result, result_line(&usage, 0)).with_state(if is_error && !stopping {
                        EventState::Failed
                    } else {
                        EventState::Done
                    }),
                    out,
                );
                out.push(ManagerEvent::Changed);
                return true;
            }
        }
        false
    }

    fn process_exited(self: &Arc<Self>, id: Uuid, generation: u64, status: i32, stderr: &str) {
        let mut out = Out::default();
        let mut finished_now = false;
        {
            let mut s = self.lock();
            if s.processes.get(&id).map(|p| p.generation) != Some(generation) {
                return;
            }
            s.processes.remove(&id);
            Self::drop_questions(&mut s, id, &mut out);
            let state = s.turns.remove(&id);
            Self::finish_live_text(&mut s, id);
            Self::expire_approvals(&mut s, id, &mut out);
            Self::steers_unread(&mut s, id, &mut out);
            let stopping = state.as_ref().is_some_and(|t| t.stopping);
            // Wat nog liep, wordt afgesloten: niets mag open blijven als het proces weg is.
            Self::settle_open_work(&mut s, id, stopping, &mut out);
            match state {
                Some(state) if !state.finished => {
                    let now = Utc::now();
                    if state.stopping {
                        Self::update(&mut s, id, |r| {
                            r.move_to(RunStatus::Stopped, None, now);
                        });
                        Self::append(&mut s, id, RunEvent::new(EventKind::System, "Gestopt."), &mut out);
                    } else {
                        let detail = clean_error(state.last_error.as_deref().unwrap_or(stderr), status);
                        Self::update(&mut s, id, |r| {
                            r.move_to(RunStatus::Failed, Some(detail.clone()), now);
                        });
                        Self::append(&mut s, id, RunEvent::new(EventKind::Error, detail), &mut out);
                        finished_now = true;
                    }
                }
                _ => {}
            }
            out.push(ManagerEvent::Changed);
        }
        self.emit(out);
        if finished_now {
            self.turn_did_finish(id);
        } else {
            self.refresh_git(id);
            self.send_queued(id);
            self.start_waiting_turns();
        }
    }

    fn settle_open_work(s: &mut Inner, id: Uuid, stopping: bool, out: &mut Out) {
        let Some(events) = s.events.get_mut(&id) else { return };
        let mut changed = false;
        for e in events.iter_mut() {
            let next = match (e.kind, e.state) {
                (EventKind::Tool | EventKind::FileChange, Some(EventState::Running)) => {
                    Some(if stopping { EventState::Failed } else { EventState::Done })
                }
                (EventKind::Assistant | EventKind::Thinking, Some(EventState::Running)) => Some(EventState::Done),
                (EventKind::Approval, Some(EventState::Pending)) => Some(EventState::Expired),
                _ => None,
            };
            if let Some(n) = next {
                e.state = Some(n);
                changed = true;
            }
        }
        if changed {
            s.dirty_events.insert(id);
            out.push(ManagerEvent::Timeline(id));
        }
    }

    /// Een beurt is klaar: momentopname (in een eigen worktree), wachtrij, git, en de app laten weten.
    fn turn_did_finish(self: &Arc<Self>, id: Uuid) {
        self.check_usage_limit(id);
        if self.recover_conversation(id) {
            return;
        }
        self.recap.note(|r, now| r.turn_ended(&format!("run-{id}"), now));
        let mut out = Out::default();
        let run = {
            let mut s = self.lock();
            let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return };
            let stopping = run.status == RunStatus::Stopped;
            let was_idle_compacting = s.idle_compacting.remove(&id);
            let turn_compacted = s.turns.get(&id).is_some_and(|t| t.compacted) || was_idle_compacting;
            if run.compacting {
                if run.status == RunStatus::Completed {
                    Self::compaction_finished(&mut s, id, &mut out);
                } else {
                    Self::compaction_failed(&mut s, id, run.status_detail.as_deref(), &mut out);
                }
            }
            Self::settle_open_work(&mut s, id, stopping, &mut out);
            if matches!(run.status, RunStatus::Failed | RunStatus::Stopped) {
                if let Some(q) = s.queues.get_mut(&id).filter(|q| !q.is_empty()) {
                    q.hold();
                    s.dirty_queues = true;
                }
            }
            if run.status == RunStatus::Completed && run.pending_handoff.is_some() {
                Self::update(&mut s, id, |r| r.pending_handoff = None);
            }
            let last = s
                .events
                .get(&id)
                .and_then(|e| e.iter().rev().find(|e| e.kind == EventKind::Assistant))
                .map(|e| e.text.clone())
                .unwrap_or_default();
            out.push(ManagerEvent::TurnFinished(run.clone(), last));
            crate::services::nook_telemetry::shared().turn_finished(&run, Utc::now());
            (run, turn_compacted)
        };
        let (run, turn_compacted) = run;
        self.emit(out);
        self.start_waiting_turns();
        self.maybe_compact_for_size(id, turn_compacted);
        let mark = Self::conversation_mark(&run);
        // A worktree on another machine is not on this computer to look at; git there says whether it is still there.
        if run.isolation == IsolationMode::Worktree
            && run.worktree_path.as_deref().is_some_and(|p| run.remote.is_some() || Path::new(p).exists())
        {
            if let Some(git) = self.git_for(&run) {
                let index = run.checkpoints.len();
                let dir = run.working_directory.clone();
                let manager = self.clone();
                let date = Utc::now();
                self.runtime.spawn_blocking(move || {
                    let r = git::checkpoint_ref(&id.to_string(), index);
                    let git_ok = git.checkpoint(&dir, &r).is_ok();
                    if git_ok || mark.is_some() {
                        let mut s = manager.lock();
                        Self::update(&mut s, id, |run| {
                            run.checkpoints.push(RunCheckpoint { r#ref: if git_ok { r } else { String::new() }, date, conversation: mark })
                        });
                    }
                    manager.refresh_git(id);
                    manager.send_queued(id);
                });
                return;
            }
        }
        if let Some(mark) = mark {
            let mut s = self.lock();
            Self::update(&mut s, id, |run| {
                run.checkpoints.push(RunCheckpoint { r#ref: String::new(), date: Utc::now(), conversation: Some(mark) });
            });
            drop(s);
            self.emit(Out(vec![ManagerEvent::Changed]));
        }
        self.refresh_git(id);
        self.send_queued(id);
    }

    /// A turn that failed because the agent lost its conversation or it no longer fits the context window
    /// (`recoverConversation`): a new conversation starts from a summary of the timeline and the turn's words go again.
    /// Once per failure: a second try that fails again is told as it is. The same for every agent.
    fn recover_conversation(self: &Arc<Self>, id: Uuid) -> bool {
        let (run, prompt, carried) = {
            let mut s = self.lock();
            if s.recovering.remove(&id) {
                return false;
            }
            let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { return false };
            if run.status != RunStatus::Failed || run.provider_session_id.is_none() {
                return false;
            }
            let Some(recovery) = run.status_detail.as_deref().and_then(super::recovery::recovery) else { return false };
            let events = s.events.get(&id).cloned().unwrap_or_default();
            let Some(prompt) = events.iter().rev().find(|e| e.kind == EventKind::User).map(|e| e.text.clone()) else { return false };
            let before: Vec<RunEvent> = {
                let last_user = events.iter().rposition(|e| e.kind == EventKind::User).unwrap_or(events.len());
                events[..last_user].to_vec()
            };
            let carried = super::handoff::render(&before, 0, run.provider.display_name(), super::handoff::TOKEN_BUDGET).map(|h| h.text);
            s.recovering.insert(id);
            s.fork_next.remove(&id);
            Self::update(&mut s, id, |r| {
                r.provider_session_id = None;
                r.extra_projects_told = None;
                r.pending_handoff = None;
                r.usage.context_tokens = None;
            });
            let mut out = Out::default();
            Self::append(
                &mut s,
                id,
                RunEvent::new(EventKind::System, tr("Nieuw gesprek", "New conversation")).with_tool("clear"),
                &mut out,
            );
            let agent = run.provider.display_name();
            let note = match recovery {
                super::recovery::Recovery::Full => trf(
                    "Dit gesprek past niet meer in de context van {agent}. Nook begon een nieuw gesprek vanuit de tijdlijn en stuurde je bericht opnieuw.",
                    "This conversation no longer fits in {agent}'s context. Nook started a new one from the timeline and sent your message again.",
                    &[("agent", &agent)],
                ),
                super::recovery::Recovery::Gone => trf(
                    "{agent} heeft dit gesprek niet meer. Nook begon een nieuw gesprek vanuit de tijdlijn en stuurde je bericht opnieuw.",
                    "{agent} no longer has this conversation. Nook started a new one from the timeline and sent your message again.",
                    &[("agent", &agent)],
                ),
            };
            Self::append(&mut s, id, RunEvent::new(EventKind::System, note), &mut out);
            drop(s);
            out.push(ManagerEvent::Changed);
            self.emit(out);
            (run, prompt, carried)
        };
        let Some(executable) = self.turn_executable(&run) else {
            self.lock().recovering.remove(&id);
            return false;
        };
        let text = match carried {
            Some(summary) => format!("{summary}\n\n{prompt}"),
            None => prompt,
        };
        // The failed turn's process may still be closing: the new conversation starts once it is gone.
        let manager = self.clone();
        self.runtime.spawn(async move {
            for _ in 0..200 {
                if !manager.lock().processes.contains_key(&id) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            manager.launch_turn(id, text, executable, false);
        });
        true
    }

    /// De beurt ging goed en het proces is weg: stuur het volgende bericht uit de wachtrij.
    fn send_queued(self: &Arc<Self>, id: Uuid) {
        let next = {
            let mut s = self.lock();
            if s.has_active_driver(id) || s.runs.iter().find(|r| r.id == id).is_none_or(|r| r.status != RunStatus::Completed) {
                return;
            }
            let Some(q) = s.queues.get_mut(&id) else { return };
            let next = q.next(false);
            s.dirty_queues = true;
            next
        };
        if let Some(m) = next {
            let _ = self.send(id, &m.text);
        }
    }

    /// Stopt de lopende beurt. Claude Code krijgt eerst een nette vraag om te onderbreken, daarna SIGINT.
    pub fn stop(self: &Arc<Self>, id: Uuid) {
        self.script_approvals.cancel_for_run(id);
        if self.cancel_waiting_turn(id) {
            return;
        }
        if self.stop_opencode_turn(id) {
            return;
        }
        let mut out = Out::default();
        let target = {
            let mut s = self.lock();
            if let Some(handle) = s.prepare_tasks.remove(&id) {
                handle.abort();
            }
            let Some(proc_) = s.processes.get(&id) else {
                Self::update(&mut s, id, |r| {
                    r.move_to(RunStatus::Stopped, None, Utc::now());
                });
                drop(s);
                self.emit(Out(vec![ManagerEvent::Changed]));
                self.start_waiting_turns();
                return;
            };
            let (pid, input, generation) = (proc_.pid, proc_.input.clone(), proc_.generation);
            if let Some(t) = s.turns.get_mut(&id) {
                t.stopping = true;
            }
            let claude = s.runs.iter().find(|r| r.id == id).is_some_and(|r| r.provider == RunProvider::Claude);
            // Codex (`turn/interrupt`) and ACP (`session/cancel`) are asked to end the turn the way Claude Code is.
            let polite: Option<Vec<String>> = match s.processes.get_mut(&id).and_then(|p| p.driver.as_mut()) {
                Some(d) => Some(d.interrupt()),
                None if claude => {
                    Some(vec![parsers::claude_interrupt(&format!("nook-stop-{}", &Uuid::new_v4().simple().to_string()[..8]))])
                }
                None => None,
            };
            Self::expire_approvals(&mut s, id, &mut out);
            Self::drop_questions(&mut s, id, &mut out);
            Self::append(&mut s, id, RunEvent::new(EventKind::System, "Stoppen…"), &mut out);
            (pid, input, generation, polite)
        };
        self.emit(out);
        let (pid, input, generation, polite) = target;
        let manager = self.clone();
        self.runtime.spawn(async move {
            if let Some(lines) = polite {
                if let Some(i) = &input {
                    for line in lines {
                        let _ = i.send(Input::Line(line));
                    }
                }
                tokio::time::sleep(Duration::from_millis(2_500)).await;
                if !manager.same_process(id, generation) {
                    return;
                }
                if let Some(i) = &input {
                    let _ = i.send(Input::Close);
                }
            }
            manager.notify_before_stop(pid);
            interrupt(pid);
            tokio::time::sleep(Duration::from_secs(4)).await;
            if manager.same_process(id, generation) {
                terminate(pid);
            }
            tokio::time::sleep(Duration::from_secs(4)).await;
            if manager.same_process(id, generation) {
                manager.force_kill(id);
            }
        });
    }

    fn same_process(&self, id: Uuid, generation: u64) -> bool {
        self.lock().processes.get(&id).map(|p| p.generation) == Some(generation)
    }

    fn force_kill(&self, id: Uuid) {
        let mut s = self.lock();
        if let Some(p) = s.processes.get_mut(&id) {
            if let Some(k) = p.kill.take() {
                let _ = k.send(());
            }
        }
    }

    // MARK: Toestemming en vragen

    pub fn decide(self: &Arc<Self>, run_id: Uuid, request_id: &str, decision: ApprovalDecision) -> Result<(), String> {
        self.decide_with_reason(run_id, request_id, decision, None)
    }

    /// Decides; with Deny and a reason the agent hears why. Claude Code and OpenCode server take it as the denial's
    /// message; the agents on a driver (Codex, ACP) have no field for it, so it goes to them as a steer, or else first
    /// in the queue.
    pub fn decide_with_reason(
        self: &Arc<Self>,
        run_id: Uuid,
        request_id: &str,
        decision: ApprovalDecision,
        reason: Option<&str>,
    ) -> Result<(), String> {
        if self.decide_opencode(run_id, request_id, decision, reason) {
            return Ok(());
        }
        let reason = reason.map(str::trim).filter(|r| !r.is_empty() && decision == ApprovalDecision::Deny).map(String::from);
        let mut tell_after = None;
        let mut out = Out::default();
        {
            let mut s = self.lock();
            let pending = s
                .approvals
                .get(&run_id)
                .and_then(|l| l.iter().find(|p| p.id == request_id))
                .cloned()
                .ok_or(tr("Deze vraag bestaat niet meer.", "This question no longer exists."))?;
            let input = s.processes.get(&run_id).and_then(|p| p.input.clone());
            let Some(input) = input else {
                Self::expire_approval(&mut s, run_id, request_id, &mut out);
                drop(s);
                self.emit(out);
                return Err(
                    tr("De agent draait niet meer; de vraag is verlopen.", "The agent no longer runs; the question has expired.").into()
                );
            };
            let allow = decision != ApprovalDecision::Deny && decision != ApprovalDecision::Terminal;
            self.recap.note(|r, now| r.decision(allow, now));
            let rules = (decision == ApprovalDecision::Always && pending.can_always()).then_some(pending.suggestions.clone()).flatten();
            let lines = match s.processes.get_mut(&run_id).and_then(|p| p.driver.as_mut()) {
                Some(d) => {
                    tell_after = reason.clone();
                    d.decide(request_id, allow, rules.is_some())
                }
                None => vec![parsers::claude_permission_response(
                    request_id,
                    allow,
                    &pending.input,
                    rules.as_ref(),
                    reason.as_deref().unwrap_or(""),
                )],
            };
            for line in lines {
                let _ = input.send(Input::Line(line));
            }
            if let Some(l) = s.approvals.get_mut(&run_id) {
                l.retain(|p| p.id != request_id);
            }
            Self::mutate(&mut s, run_id, pending.event_id, &mut out, |e| {
                e.state = Some(if allow { EventState::Allowed } else { EventState::Denied })
            });
            if s.approvals.get(&run_id).is_none_or(Vec::is_empty) && s.questions.get(&run_id).is_none_or(Vec::is_empty) {
                Self::update(&mut s, run_id, |r| {
                    r.move_to(RunStatus::Running, None, Utc::now());
                });
            }
            out.push(ManagerEvent::ApprovalGone(format!("run-{request_id}")));
            out.push(ManagerEvent::Changed);
        }
        self.emit(out);
        if let Some(text) = tell_after {
            if !self.steer(run_id, &text) {
                self.enqueue(run_id, &text);
            }
        }
        Ok(())
    }

    fn expire_approval(s: &mut Inner, run_id: Uuid, request_id: &str, out: &mut Out) {
        let Some(pending) = s.approvals.get(&run_id).and_then(|l| l.iter().find(|p| p.id == request_id)).cloned() else { return };
        if let Some(l) = s.approvals.get_mut(&run_id) {
            l.retain(|p| p.id != request_id);
        }
        Self::mutate(s, run_id, pending.event_id, out, |e| e.state = Some(EventState::Expired));
        out.push(ManagerEvent::ApprovalGone(format!("run-{request_id}")));
    }

    fn expire_approvals(s: &mut Inner, run_id: Uuid, out: &mut Out) {
        let ids: Vec<String> = s.approvals.get(&run_id).map(|l| l.iter().map(|p| p.id.clone()).collect()).unwrap_or_default();
        for id in ids {
            Self::expire_approval(s, run_id, &id, out);
        }
        s.approvals.remove(&run_id);
    }

    fn drop_questions(s: &mut Inner, run_id: Uuid, out: &mut Out) {
        for q in s.questions.remove(&run_id).unwrap_or_default() {
            out.push(ManagerEvent::QuestionGone(format!("runq:{run_id}:{}", q.id)));
        }
        Self::sync_waiting(s, run_id);
    }

    /// Beantwoordt een meerkeuzevraag: per vraag de gekozen labels.
    pub fn answer_question(self: &Arc<Self>, run_id: Uuid, request_id: &str, selections: &[Vec<String>]) -> Result<(), String> {
        let mut out = Out::default();
        {
            let mut s = self.lock();
            let q = s
                .questions
                .get(&run_id)
                .and_then(|l| l.iter().find(|q| q.id == request_id))
                .cloned()
                .ok_or(tr("Deze vraag bestaat niet meer.", "This question no longer exists."))?;
            if q.restored {
                // Nobody waits for it any more: the answer reaches the agent as a message and picks the conversation up.
                if let Some(l) = s.questions.get_mut(&run_id) {
                    l.retain(|x| x.id != request_id);
                }
                Self::sync_waiting(&mut s, run_id);
                out.push(ManagerEvent::QuestionGone(format!("runq:{run_id}:{request_id}")));
                out.push(ManagerEvent::Changed);
                let text = super::restart::answer_message(&q.items, selections, true);
                drop(s);
                self.emit(out);
                return self.send(run_id, &text);
            }
            if s.opencode_forms.contains_key(request_id) {
                drop(s);
                if self.answer_opencode_question(run_id, request_id, selections) {
                    return Ok(());
                }
                return Err(tr("Deze vraag bestaat niet meer.", "This question no longer exists.").into());
            }
            let input = s
                .processes
                .get(&run_id)
                .and_then(|p| p.input.clone())
                .ok_or(tr("De agent draait niet meer.", "The agent no longer runs."))?;
            let answers: Vec<(String, Vec<String>)> =
                q.items.iter().zip(selections).map(|(i, sel)| (i.question.clone(), sel.clone())).collect();
            let lines = match s.processes.get_mut(&run_id).and_then(|p| p.driver.as_mut()) {
                Some(d) => d.answer(request_id, &answers).unwrap_or_default(),
                None => vec![parsers::claude_question_answer(request_id, &q.input, &answers)],
            };
            for line in lines {
                let _ = input.send(Input::Line(line));
            }
            if let Some(l) = s.questions.get_mut(&run_id) {
                l.retain(|x| x.id != request_id);
            }
            Self::sync_waiting(&mut s, run_id);
            let event = s
                .events
                .get(&run_id)
                .and_then(|l| l.iter().rev().find(|e| e.kind == EventKind::Approval && e.call_id.as_deref() == Some(request_id)))
                .map(|e| e.id);
            let summary = selections.iter().flatten().cloned().collect::<Vec<_>>().join(", ");
            if let Some(e) = event {
                Self::mutate(&mut s, run_id, e, &mut out, |e| {
                    e.state = Some(EventState::Allowed);
                    e.output = Some(format!("Je koos: {summary}"));
                });
            }
            if s.approvals.get(&run_id).is_none_or(Vec::is_empty) && s.questions.get(&run_id).is_none_or(Vec::is_empty) {
                Self::update(&mut s, run_id, |r| {
                    r.move_to(RunStatus::Running, None, Utc::now());
                });
            }
            out.push(ManagerEvent::QuestionGone(format!("runq:{run_id}:{request_id}")));
            out.push(ManagerEvent::Changed);
        }
        self.emit(out);
        Ok(())
    }

    // MARK: Beheer

    pub fn rename(&self, id: Uuid, title: &str) {
        let clean: String = title.trim().chars().take(120).collect();
        if clean.is_empty() {
            return;
        }
        let mut s = self.lock();
        Self::update(&mut s, id, |r| r.title = clean);
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    /// Sets or clears a session's active goal (`/goal`, AG-67). Empty/whitespace clears it.
    pub fn set_goal(&self, id: Uuid, goal: Option<String>) -> Result<Option<String>, String> {
        let normalized = super::context_usage::normalize_goal(goal.as_deref());
        let mut s = self.lock();
        if !s.runs.iter().any(|r| r.id == id) {
            return Err(tr("Deze sessie bestaat niet meer.", "This session no longer exists.").into());
        }
        Self::update(&mut s, id, |r| {
            r.goal = normalized.clone();
            r.updated_at = Utc::now();
        });
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
        Ok(normalized)
    }

    /// Computes the context window breakdown and compaction pressure for a session (AG-65, AG-66 & AG-32).
    pub fn context_usage(&self, id: Uuid) -> Option<super::context_usage::ContextUsage> {
        let (mut run, events, offered_commands) = {
            let mut s = self.lock();
            Self::load_timeline(&self.store, &mut s, id);
            let run = s.runs.iter().find(|r| r.id == id)?.clone();
            let live_context = s.turns.get(&id).filter(|t| !t.finished).and_then(|t| t.last_context);
            let mut run = run;
            if let Some(live) = live_context {
                run.usage.context_tokens = Some(live);
            }
            let events = s.events.get(&id).cloned().unwrap_or_default();
            let offered_commands: Vec<String> =
                s.commands.get(&id).map(|cmds| cmds.iter().map(|c| c.name.clone()).collect()).unwrap_or_default();
            (run, events, offered_commands)
        };
        // If context_window is not yet reported on an active compaction turn, keep computing when window is known.
        if run.usage.context_window.is_none() && run.usage.context_tokens.is_some() {
            run.usage.context_window = None;
        }
        let auto_compact_at = self.auto_compact_at(&run, &offered_commands);
        super::context_usage::compute_with_mark(&run, &events, auto_compact_at)
    }

    /// Computes where automatic compaction happens for `run`, combining Nook's `SizeCompaction` limit with Claude Code's
    /// own `autoCompactWindow` when present (`AutoCompactMark` / AG-32).
    fn auto_compact_at(&self, run: &WorkspaceRun, offered_commands: &[String]) -> Option<u64> {
        let nook_limit = if super::token_savings::can_compact(run.provider, offered_commands) {
            super::token_savings::SizeCompaction::limit(super::token_savings::auto_compact_tokens(), run.usage.context_window)
        } else {
            None
        };
        let agent_threshold = match run.provider {
            RunProvider::Claude => {
                let env = (self.hooks.account_environment)(&run.profile_id);
                let config_dir = env.get("CLAUDE_CONFIG_DIR").map(String::as_str);
                let files = super::token_savings::ClaudeToolSearch::settings_files(&run.working_directory, config_dir);
                let model = run.resolved_model.as_deref().unwrap_or(&run.model);
                let window = super::token_savings::AutoCompactMark::claude_window(&files, model);
                super::token_savings::AutoCompactMark::claude_threshold(window, run.usage.context_window)
            }
            _ => None,
        };
        super::token_savings::AutoCompactMark::tokens(nook_limit, agent_threshold)
    }

    /// Triggers a delayed quiet `/compact` turn after a completed turn whose context crossed `SizeCompaction` (AG-32).
    fn maybe_compact_for_size(self: &Arc<Self>, id: Uuid, already_compacted: bool) {
        let should = {
            let s = self.lock();
            let Some(run) = s.runs.iter().find(|r| r.id == id) else { return };
            let offered: Vec<String> = s.commands.get(&id).map(|cmds| cmds.iter().map(|c| c.name.clone()).collect()).unwrap_or_default();
            let holds = !s.approvals.get(&id).is_none_or(Vec::is_empty)
                || !s.questions.get(&id).is_none_or(Vec::is_empty)
                || run.pending_handoff.is_some()
                || run.pending_rollback.is_some();
            super::token_savings::SizeCompaction::should_compact(
                super::token_savings::auto_compact_tokens(),
                run.usage.context_tokens,
                run.usage.context_window,
                super::token_savings::can_compact(run.provider, &offered),
                run.status == RunStatus::Completed,
                holds,
                false,
                already_compacted,
            )
        };
        if !should {
            return;
        }
        let manager = self.clone();
        self.runtime.spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(1_500)).await;
            let executable = {
                let mut s = manager.lock();
                if s.quitting || s.has_active_driver(id) || s.idle_compacting.contains(&id) {
                    return;
                }
                let Some(run) = s.runs.iter().find(|r| r.id == id) else { return };
                if run.status != RunStatus::Completed {
                    return;
                }
                let Some(exec) = (manager.hooks.executable)(run.provider) else { return };
                s.idle_compacting.insert(id);
                exec
            };
            manager.launch_turn(id, "/compact".into(), executable, false);
        });
    }

    /// Scans idle sessions and sends a quiet `/compact` before their prompt cache expires (`IdleCompaction` / AG-32).
    pub fn check_idle_compactions(self: &Arc<Self>) {
        if !super::token_savings::idle_compaction_enabled() {
            return;
        }
        let now = Utc::now();
        let due: Vec<(Uuid, String)> = {
            let mut s = self.lock();
            if s.quitting {
                return;
            }
            let mut due = Vec::new();
            let snapshot: Vec<WorkspaceRun> = s.runs.iter().filter(|r| r.prompt_cache.is_some()).cloned().collect();
            for run in snapshot {
                let id = run.id;
                if s.has_active_driver(id) || s.idle_compacting.contains(&id) {
                    continue;
                }
                let holds = !s.approvals.get(&id).is_none_or(Vec::is_empty)
                    || !s.questions.get(&id).is_none_or(Vec::is_empty)
                    || !s.queues.get(&id).is_none_or(MessageQueue::is_empty)
                    || run.pending_handoff.is_some()
                    || run.pending_rollback.is_some();
                let candidate = super::token_savings::IdleCandidate {
                    agent_reports_cache_lifetime: run.provider.capabilities().reports_prompt_cache_lifetime,
                    status: run.status,
                    archived: run.archived,
                    settled: false,
                    snoozed_until: None,
                    context_tokens: run.usage.context_tokens,
                    cache: run.prompt_cache.clone(),
                    holds_for_you: holds,
                    is_remote: run.remote.is_some(),
                };
                if let Some(fire) = super::token_savings::IdleCompaction::fire_date(&candidate, now) {
                    if fire <= now {
                        if let Some(exec) = (self.hooks.executable)(run.provider) {
                            s.idle_compacting.insert(id);
                            due.push((id, exec));
                        }
                    }
                }
            }
            due
        };
        for (id, exec) in due {
            self.launch_turn(id, "/compact".into(), exec, false);
        }
    }

    /// Whether the session should offer a "Compact first" chip before sending the next message (`ReturnCompaction` / AG-32).
    pub fn offers_compact_first(&self, id: Uuid) -> bool {
        let s = self.lock();
        let Some(run) = s.runs.iter().find(|r| r.id == id) else { return false };
        let offered: Vec<String> = s.commands.get(&id).map(|cmds| cmds.iter().map(|c| c.name.clone()).collect()).unwrap_or_default();
        let candidate = super::token_savings::ReturnCandidate {
            agent_reports_cache_lifetime: run.provider.capabilities().reports_prompt_cache_lifetime,
            can_compact: super::token_savings::can_compact(run.provider, &offered),
            enabled: super::token_savings::idle_compaction_enabled(),
            status: run.status,
            context_tokens: run.usage.context_tokens,
            cache: run.prompt_cache.clone(),
            is_remote: false,
        };
        super::token_savings::ReturnCompaction::offers(&candidate, Utc::now())
    }

    pub fn set_archived(&self, id: Uuid, archived: bool) {
        let mut s = self.lock();
        if s.runs.iter().find(|r| r.id == id).is_some_and(|r| archived && r.status.is_active()) {
            return;
        }
        Self::update(&mut s, id, |r| r.archived = archived);
        if archived {
            Self::clear_usage_limit(&mut s, id);
        }
        drop(s);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    // MARK: Gebruikslimieten

    /// Claude Code meldde een limiet tijdens de beurt: een geblokkeerd venster komt (één keer) in de tijdlijn.
    fn note_claude_limit(s: &mut Inner, id: Uuid, event: limits::ClaudeLimitEvent, out: &mut Out) {
        let Some(turn) = s.turns.get_mut(&id) else { return };
        if event.blocked {
            let first = turn.limit_windows.is_empty();
            turn.limit_windows.insert(event.window, event.resets_at);
            if first {
                Self::append(s, id, RunEvent::new(EventKind::System, limits::limit_text(event.resets_at, Utc::now())), out);
            }
        } else {
            turn.limit_windows.remove(&event.window);
        }
    }

    /// Na een beurt: stopte een gebruikslimiet hem? Dan wacht de sessie op de reset (en gaat dan door, als dat aan staat).
    fn check_usage_limit(self: &Arc<Self>, id: Uuid) {
        {
            let mut s = self.lock();
            let Some(known) = s.limited.remove(&id) else { return };
            if s.runs.iter().find(|r| r.id == id).is_none_or(|r| r.status != RunStatus::Failed) {
                return;
            }
            let auto = (self.hooks.auto_resume_limited)() && known.is_some();
            Self::update(&mut s, id, |r| {
                r.limited_at = Some(Utc::now());
                r.limit_reset_at = known;
                r.auto_resume = auto;
            });
        }
        self.arm_limit_resume(id);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    /// "Hervat bij reset" aan of uit voor deze sessie.
    pub fn set_auto_resume(self: &Arc<Self>, id: Uuid, on: bool) {
        {
            let mut s = self.lock();
            if s.runs.iter().find(|r| r.id == id).is_none_or(|r| r.limited_at.is_none() || r.limit_reset_at.is_none()) {
                return;
            }
            Self::update(&mut s, id, |r| r.auto_resume = on);
        }
        self.arm_limit_resume(id);
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    fn clear_usage_limit(s: &mut Inner, id: Uuid) {
        s.limit_resumes.remove(&id);
        s.limited.remove(&id);
        if s.runs.iter().find(|r| r.id == id).is_some_and(|r| r.limited_at.is_some()) {
            Self::update(s, id, |r| {
                r.limited_at = None;
                r.limit_reset_at = None;
                r.auto_resume = false;
            });
        }
    }

    fn arm_limit_resume(self: &Arc<Self>, id: Uuid) {
        let (token, wait) = {
            let mut s = self.lock();
            s.limit_resumes.remove(&id);
            let Some(run) = s.runs.iter().find(|r| r.id == id) else { return };
            let (true, Some(reset)) = (run.auto_resume, run.limit_reset_at) else { return };
            // Even na de reset, zodat de limiet echt weer vrij is.
            let wait = (reset - Utc::now()).num_milliseconds().max(0) as u64 + 20_000;
            s.generation += 1;
            let token = s.generation;
            s.limit_resumes.insert(id, token);
            (token, wait)
        };
        let manager = self.clone();
        self.runtime.spawn(async move {
            tokio::time::sleep(Duration::from_millis(wait)).await;
            manager.resume_after_limit(id, token);
        });
    }

    /// Vlak voor het versturen opnieuw gecontroleerd: nog steeds aan het wachten, nog steeds gewild, niets open, niet
    /// gearchiveerd.
    fn resume_after_limit(self: &Arc<Self>, id: Uuid, token: u64) {
        {
            let mut s = self.lock();
            if s.limit_resumes.get(&id) != Some(&token) {
                return;
            }
            s.limit_resumes.remove(&id);
            let Some(run) = s.runs.iter().find(|r| r.id == id) else { return };
            let ready = run.auto_resume
                && run.limited_at.is_some()
                && run.limit_reset_at.is_some_and(|r| r <= Utc::now())
                && !run.archived
                && !run.status.is_active()
                && s.approvals.get(&id).is_none_or(Vec::is_empty)
                && s.questions.get(&id).is_none_or(Vec::is_empty);
            if !ready {
                return;
            }
            let mut out = Out::default();
            Self::append(
                &mut s,
                id,
                RunEvent::new(
                    EventKind::System,
                    tr("De gebruikslimiet is vrij: de sessie gaat verder.", "The usage limit has reset: the session carries on."),
                ),
                &mut out,
            );
            drop(s);
            self.emit(out);
        }
        let _ = self.send(id, limits::RESUME_MESSAGE);
    }

    pub fn mark_reviewed(&self, id: Uuid) {
        let mut s = self.lock();
        Self::update(&mut s, id, |r| r.reviewed_at = Some(Utc::now()));
    }

    /// Haalt een sessie uit Nook. De map of worktree blijft staan; een lopende sessie nooit.
    pub fn delete(&self, id: Uuid) -> Result<(), String> {
        let run = {
            let mut s = self.lock();
            let run = s
                .runs
                .iter()
                .find(|r| r.id == id)
                .cloned()
                .ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
            if run.status.is_active() || s.has_active_driver(id) {
                return Err(tr("Kan niet terwijl de agent werkt.", "Not possible while the agent works.").into());
            }
            s.runs.retain(|r| r.id != id);
            s.events.remove(&id);
            s.approvals.remove(&id);
            s.questions.remove(&id);
            s.queues.remove(&id);
            s.capacity.forget(id);
            s.worktree_setups.remove(&id);
            if let Some(handle) = s.prepare_tasks.remove(&id) {
                handle.abort();
            }
            Self::forget_connector_sign_ins_locked(&mut s, id);
            s.mcp_app_contexts.remove(&id);
            s.bridge_tokens.remove(&id);
            s.git.remove(&id);
            s.dirty_runs = true;
            s.dirty_queues = true;
            run
        };
        self.script_approvals.cancel_for_run(id);
        self.close_opencode_session(id);
        self.store.delete_events(id);
        if let (Some(root), Some(git)) = (&run.repo_root, self.git_for(&run)) {
            if !run.checkpoints.is_empty() {
                git.remove_checkpoints(root, &id.to_string());
            }
        }
        self.emit(Out(vec![ManagerEvent::Changed]));
        Ok(())
    }

    // MARK: Git

    /// A folder became a git repository (`git init` on a session without a project): the sessions working there get it
    /// as their repository, and their changes are read.
    pub fn adopt_repository(self: &Arc<Self>, dir: &str) {
        let clean = dir.trim_end_matches(['/', '\\']);
        let ids: Vec<Uuid> = {
            let mut s = self.lock();
            let ids: Vec<Uuid> = s
                .runs
                .iter()
                .filter(|r| r.repo_root.is_none() && r.working_directory.trim_end_matches(['/', '\\']) == clean)
                .map(|r| r.id)
                .collect();
            for id in &ids {
                Self::update(&mut s, *id, |r| r.repo_root = Some(clean.to_string()));
            }
            ids
        };
        for id in ids {
            self.refresh_git(id);
        }
        self.emit(Out(vec![ManagerEvent::Changed]));
    }

    pub fn refresh_git(self: &Arc<Self>, id: Uuid) {
        let Some(run) = self.run(id).filter(|r| r.repo_root.is_some()) else { return };
        let Some(git) = self.git_for(&run) else { return };
        {
            let mut s = self.lock();
            s.git.entry(id).or_default().loading = true;
        }
        let manager = self.clone();
        self.runtime.spawn_blocking(move || {
            let dir = run.working_directory.clone();
            let mut snap = GitSnapshot::default();
            if run.remote.is_some() || Path::new(&dir).exists() {
                match git.status(&dir) {
                    Ok(st) => snap.status = Some(st),
                    Err(e) => snap.error = Some(e.0),
                }
                if let Some(base) = &run.base_branch {
                    if let Some((a, b)) = git.divergence(&dir, base) {
                        snap.ahead = Some(a);
                        snap.behind = Some(b);
                    }
                }
            } else {
                snap.folder_gone = true;
                snap.error =
                    Some(trf("De werkmap bestaat niet meer: {dir}", "The working folder no longer exists: {dir}", &[("dir", &dir)]));
            }
            {
                let mut s = manager.lock();
                if let Some(st) = &snap.status {
                    let count = st.files.len() as u32;
                    let added = st.files.iter().filter_map(|f| f.added).sum::<u64>();
                    let removed = st.files.iter().filter_map(|f| f.removed).sum::<u64>();
                    Self::update(&mut s, id, |r| {
                        r.changed_files = Some(count);
                        r.lines_added = Some(added);
                        r.lines_removed = Some(removed);
                    });
                }
                s.git.insert(id, snap);
            }
            manager.emit(Out(vec![ManagerEvent::Changed]));
        });
    }

    pub fn diff(&self, id: Uuid, file: &git::FileChange) -> Result<String, String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        git.diff(&run.working_directory, file).map_err(|e| e.0)
    }

    pub fn commit(self: &Arc<Self>, id: Uuid, message: &str, paths: &[String]) -> Result<String, String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        if run.status.is_active() {
            return Err(tr("Kan niet terwijl de agent werkt.", "Not possible while the agent works.").into());
        }
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        let sha = git.commit(&run.working_directory, message, paths).map_err(|e| e.0)?;
        let mut out = Out::default();
        {
            let mut s = self.lock();
            Self::append(
                &mut s,
                id,
                RunEvent::new(EventKind::System, format!("Commit {sha}: {}", tool_summary::one_line(message, 80))),
                &mut out,
            );
            Self::update(&mut s, id, |r| r.reviewed_at = Some(Utc::now()));
        }
        self.emit(out);
        self.refresh_git(id);
        Ok(sha)
    }

    pub fn push(self: &Arc<Self>, id: Uuid) -> Result<String, String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        let dir = &run.working_directory;
        let branch = git.current_branch(dir).ok_or(tr("Er is geen branch uitgecheckt.", "No branch is checked out."))?;
        let remotes = git.remotes(dir);
        let remote = if remotes.iter().any(|r| r == "origin") {
            "origin".to_string()
        } else {
            remotes.first().cloned().unwrap_or_else(|| "origin".into())
        };
        git.push(dir, &remote, &branch).map_err(|e| e.0)?;
        let mut out = Out::default();
        Self::append(&mut self.lock(), id, RunEvent::new(EventKind::System, format!("Gepusht: {branch} naar {remote}")), &mut out);
        self.emit(out);
        self.refresh_git(id);
        Ok(branch)
    }

    /// Een nieuwe branch voor een nieuwe pull request, met de niet-gecommitte wijzigingen mee. Geeft de naam en het
    /// snijpunt voor `move_onto_base`.
    pub fn start_branch(self: &Arc<Self>, id: Uuid, topic: &str) -> Result<(String, Option<String>), String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        if run.status.is_active() {
            return Err(tr("Kan niet terwijl de agent werkt.", "Not possible while the agent works.").into());
        }
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        let dir = &run.working_directory;
        let name = super::models::branch_name(topic, Uuid::new_v4());
        let cut = git.start_branch(dir, &name, &Self::push_remote(git, dir)).map_err(|e| e.0)?;
        let mut out = Out::default();
        {
            let mut s = self.lock();
            Self::append(
                &mut s,
                id,
                RunEvent::new(
                    EventKind::System,
                    trf(
                        "Branch {name} gestart voor een nieuwe pull request",
                        "Started branch {name} for a new pull request",
                        &[("name", &name)],
                    ),
                ),
                &mut out,
            );
            Self::update(&mut s, id, |r| r.branch = Some(name.clone()));
        }
        self.emit(out);
        self.refresh_git(id);
        Ok((name, cut))
    }

    /// Alleen het nieuwe werk in de nieuwe pull request: de commits na `cut` op de basis van de sessie.
    pub fn move_onto_base(self: &Arc<Self>, id: Uuid, cut: &str) -> Result<bool, String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        let dir = &run.working_directory;
        let remote = Self::push_remote(git, dir);
        let base = git
            .default_branch(dir, &remote)
            .or_else(|| run.base_branch.clone().map(|b| b.trim_start_matches("origin/").to_string()))
            .ok_or(tr("De basisbranch is onbekend.", "The base branch is unknown."))?;
        let moved = git.move_onto_base(dir, &base, &remote, cut);
        self.refresh_git(id);
        Ok(moved)
    }

    fn push_remote(git: &Git, dir: &str) -> String {
        let remotes = git.remotes(dir);
        if remotes.iter().any(|r| r == "origin") {
            "origin".to_string()
        } else {
            remotes.first().cloned().unwrap_or_else(|| "origin".into())
        }
    }

    /// Alleen fast-forward, nooit terwijl de agent werkt.
    pub fn pull(self: &Arc<Self>, id: Uuid) -> Result<(), String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        if run.status.is_active() {
            return Err(tr("Kan niet terwijl de agent werkt.", "Not possible while the agent works.").into());
        }
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        git.pull_fast_forward(&run.working_directory).map_err(|e| e.0)?;
        self.note(id, tr("Gepulld (alleen fast-forward)", "Pulled (fast-forward only)"));
        self.refresh_git(id);
        Ok(())
    }

    /// Een systeemregel in de tijdlijn (bijvoorbeeld "Pull request geopend: …").
    pub fn note(&self, id: Uuid, text: &str) {
        let mut out = Out::default();
        Self::append(&mut self.lock(), id, RunEvent::new(EventKind::System, text), &mut out);
        self.emit(out);
    }

    /// A card a bridge tool puts in the session's own timeline (`session_suggest`'s suggestion, `render_page`'s page).
    pub fn append_event(&self, id: Uuid, event: RunEvent) {
        let mut out = Out::default();
        Self::append(&mut self.lock(), id, event, &mut out);
        self.emit(out);
    }

    /// Changes one event of a session's timeline in place (a suggestion card after you chose on it). False when the
    /// session or the event is gone.
    pub fn change_event(&self, id: Uuid, event_id: Uuid, change: impl FnOnce(&mut RunEvent)) -> bool {
        let mut out = Out::default();
        let mut found = false;
        {
            let mut s = self.lock();
            Self::mutate(&mut s, id, event_id, &mut out, |e| {
                found = true;
                change(e);
            });
        }
        self.emit(out);
        found
    }

    /// One event of a session's timeline by id.
    pub fn event(&self, id: Uuid, event_id: Uuid) -> Option<RunEvent> {
        self.lock().events.get(&id).and_then(|l| l.iter().rev().find(|e| e.id == event_id).cloned())
    }

    /// The first line of a session that someone else started ("Started by …", "Delegated by …"): a note tagged
    /// `origin`, so the transcript draws it with the Mac's arrow (`TranscriptWorkLine`) instead of an info mark.
    pub fn note_origin(&self, id: Uuid, text: &str) {
        let mut out = Out::default();
        Self::append(&mut self.lock(), id, RunEvent::new(EventKind::System, text).with_tool("origin"), &mut out);
        self.emit(out);
    }

    /// `/clear` (`clearConversation` on the Mac): the session goes on in a new, empty conversation with the same agent,
    /// in the same folder and on the same branch. The agent forgets everything so far; the timeline stays, with a
    /// divider (`tool: "clear"`) where the new conversation starts. Not while the agent works. The same for every agent:
    /// each one starts its next turn without a session to resume.
    pub fn clear_conversation(&self, id: Uuid) -> bool {
        let cleared = self.update_between_turns(id, |r| {
            r.provider_session_id = None;
            r.extra_projects_told = None;
            r.pending_handoff = None;
            r.conversation = None;
            r.pending_rollback = None;
            r.goal = None;
            r.compacting = false;
        });
        if cleared {
            self.close_opencode_session(id);
        }
        let mut out = Out::default();
        let event = if cleared {
            RunEvent::new(EventKind::System, tr("Nieuw gesprek", "New conversation")).with_tool("clear")
        } else {
            RunEvent::new(EventKind::System, tr("/clear wacht tot de agent gestopt is.", "/clear waits until the agent has stopped."))
        };
        if self.run(id).is_some() {
            let mut s = self.lock();
            if cleared {
                Self::forget_connector_sign_ins_locked(&mut s, id);
                s.mcp_app_contexts.remove(&id);
            }
            Self::append(&mut s, id, event, &mut out);
            drop(s);
            self.emit(out);
        }
        cleared
    }

    /// Changes a session between turns, for features in their own files (handing it to another agent, `handoff.rs`).
    /// `false` while it works or when it is gone; nothing changes then.
    pub fn update_between_turns(&self, id: Uuid, change: impl FnOnce(&mut WorkspaceRun)) -> bool {
        let mut s = self.lock();
        let free = s.runs.iter().any(|r| r.id == id && !r.status.is_active()) && !s.has_active_driver(id);
        if free {
            Self::update(&mut s, id, change);
        }
        drop(s);
        if free {
            self.emit(Out(vec![ManagerEvent::Changed]));
        }
        free
    }

    /// The `/` commands the session's agent announced itself (`acpCommands` on the Mac).
    pub fn agent_commands(&self, id: Uuid) -> Vec<driver::SlashCommand> {
        self.lock().commands.get(&id).cloned().unwrap_or_default()
    }

    /// The process of the agent working for a session now, for its CPU and memory (`agentPIDs` on the Mac).
    pub fn agent_pid(&self, id: Uuid) -> Option<u32> {
        let s = self.lock();
        s.processes
            .get(&id)
            .and_then(|p| p.pid)
            .or_else(|| s.opencode_links.get(&id).and_then(|l| s.opencode_hosts.get(&l.host)).and_then(|h| h.pid()))
    }

    // MARK: Connector sign-in (AG-31)

    /// Connectors waiting for the user to sign in, keyed by session id (`connectorSignIns` on the Mac).
    pub fn connector_sign_ins(&self) -> HashMap<Uuid, Vec<super::connector_sign_in::ConnectorSignIn>> {
        self.lock().connector_sign_ins.clone()
    }

    /// Connectors waiting for the user to sign in for one session.
    pub fn connector_sign_ins_for(&self, id: Uuid) -> Vec<super::connector_sign_in::ConnectorSignIn> {
        self.lock().connector_sign_ins.get(&id).cloned().unwrap_or_default()
    }

    /// Records the connectors that need sign-in for `id` (empty clears them) and propagates newly connected servers
    /// to sibling sessions on the same agent account.
    pub fn note_connectors_needing_sign_in(&self, id: Uuid, names: Vec<String>) {
        let mut out = Out::default();
        {
            let mut s = self.lock();
            Self::note_connectors_needing_sign_in_locked(&mut s, id, names, &mut out);
        }
        self.emit(out);
    }

    fn note_connectors_needing_sign_in_locked(s: &mut Inner, id: Uuid, names: Vec<String>, out: &mut Out) {
        let current = s.connector_sign_ins.get(&id).cloned().unwrap_or_default();
        let merged = super::connector_sign_in::merge_sign_ins(&names, &current);
        let connected: Vec<super::connector_sign_in::ConnectorSignIn> =
            current.iter().filter(|c| c.waiting && !names.contains(&c.name)).cloned().collect();
        for done in &connected {
            if let Some(handle) = s.connector_checks.get_mut(&id).and_then(|m| m.remove(&done.name)) {
                handle.abort();
            }
            Self::append(
                s,
                id,
                RunEvent::new(
                    EventKind::System,
                    trf(
                        "{title} is verbonden. De agent kan hem vanaf het volgende bericht gebruiken.",
                        "{title} is connected. The agent can use it from your next message.",
                        &[("title", &done.title)],
                    ),
                ),
                out,
            );
        }
        if merged != current {
            if merged.is_empty() {
                s.connector_sign_ins.remove(&id);
            } else {
                s.connector_sign_ins.insert(id, merged);
            }
            out.push(ManagerEvent::Changed);
        }
        if !connected.is_empty() {
            let connected_names: Vec<String> = connected.into_iter().map(|c| c.name).collect();
            Self::share_connector_sign_ins_locked(s, id, &connected_names, out);
        }
    }

    /// Removes newly connected servers from sibling sessions of the same agent & account, and reconnects them on any
    /// sibling process that is currently open (`shareConnectorSignIns` on the Mac).
    fn share_connector_sign_ins_locked(s: &mut Inner, id: Uuid, names: &[String], out: &mut Out) {
        let Some(source) = s.runs.iter().find(|r| r.id == id).cloned() else { return };
        let account = super::connector_sign_in::account_key(source.provider, &source.profile_id, None);
        let siblings: Vec<(Uuid, RunProvider, Vec<String>)> = s
            .connector_sign_ins
            .iter()
            .filter(|(other, _)| **other != id)
            .filter_map(|(other, list)| {
                let run = s.runs.iter().find(|r| r.id == *other)?;
                if super::connector_sign_in::account_key(run.provider, &run.profile_id, None) != account {
                    return None;
                }
                let signed_in: Vec<String> = list.iter().map(|c| c.name.clone()).filter(|n| names.contains(n)).collect();
                (!signed_in.is_empty()).then_some((*other, run.provider, signed_in))
            })
            .collect();
        for (other, provider, signed_in) in siblings {
            for name in &signed_in {
                if let Some(handle) = s.connector_checks.get_mut(&other).and_then(|m| m.remove(name)) {
                    handle.abort();
                }
            }
            if let Some(list) = s.connector_sign_ins.get_mut(&other) {
                list.retain(|c| !signed_in.contains(&c.name));
                if list.is_empty() {
                    s.connector_sign_ins.remove(&other);
                }
            }
            out.push(ManagerEvent::Changed);
            Self::reconnect_connectors_locked(s, other, provider, &signed_in);
        }
    }

    fn reconnect_connectors_locked(s: &mut Inner, id: Uuid, provider: RunProvider, names: &[String]) {
        let Some(proc) = s.processes.get_mut(&id) else { return };
        let Some(input) = proc.input.clone() else { return };
        match provider {
            RunProvider::Claude => {
                for name in names {
                    let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
                    let _ = input.send(Input::Line(parsers::claude_mcp_reconnect(&req_id, name)));
                }
            }
            RunProvider::Codex => {
                if let Some(lines) = proc.driver.as_mut().and_then(|d| d.reconnect_connectors(names)) {
                    for line in lines {
                        let _ = input.send(Input::Line(line));
                    }
                }
            }
            _ => {}
        }
    }

    /// Hides the given connectors in `id`: cancels any active sign-in wait so the banner above the composer disappears.
    pub fn hide_connector_sign_ins(&self, id: Uuid, names: &[String]) {
        let mut changed = false;
        {
            let mut s = self.lock();
            for name in names {
                if let Some(handle) = s.connector_checks.get_mut(&id).and_then(|m| m.remove(name)) {
                    handle.abort();
                }
                if let Some(list) = s.connector_sign_ins.get_mut(&id) {
                    if let Some(item) = list.iter_mut().find(|c| c.name == *name) {
                        if item.waiting {
                            item.waiting = false;
                            changed = true;
                        }
                    }
                }
            }
        }
        if changed {
            self.emit(Out(vec![ManagerEvent::Changed]));
        }
    }

    fn forget_connector_sign_ins_locked(s: &mut Inner, id: Uuid) {
        if let Some(checks) = s.connector_checks.remove(&id) {
            for (_, handle) in checks {
                handle.abort();
            }
        }
        s.connector_sign_ins.remove(&id);
    }

    fn set_connector_waiting(&self, id: Uuid, name: &str, waiting: bool) {
        let mut changed = false;
        {
            let mut s = self.lock();
            if let Some(list) = s.connector_sign_ins.get_mut(&id) {
                if let Some(item) = list.iter_mut().find(|c| c.name == name) {
                    if item.waiting != waiting {
                        item.waiting = waiting;
                        changed = true;
                    }
                }
            }
        }
        if changed {
            self.emit(Out(vec![ManagerEvent::Changed]));
        }
    }

    /// Asks the session's agent for a connector's sign-in URL, opens it with `open_url`, and polls every 4 seconds (up
    /// to 5 minutes) until the connector connects (`signInConnector` on the Mac, AG-31).
    pub async fn sign_in_connector(self: &Arc<Self>, id: Uuid, name: String, open_url: Arc<dyn Fn(&str) + Send + Sync>) {
        self.sign_in_connector_with_timing(id, name, open_url, Duration::from_secs(300), Duration::from_secs(4)).await;
    }

    async fn sign_in_connector_with_timing(
        self: &Arc<Self>,
        id: Uuid,
        name: String,
        open_url: Arc<dyn Fn(&str) + Send + Sync>,
        wait_limit: Duration,
        poll_interval: Duration,
    ) {
        let Some(run) = self.run(id) else { return };
        match run.provider {
            RunProvider::Claude => {
                self.sign_in_claude_connector(id, &run, name, open_url, wait_limit, poll_interval).await;
            }
            RunProvider::Codex => {
                self.sign_in_codex_connector(id, &run, name, open_url, wait_limit, poll_interval).await;
            }
            _ => {}
        }
    }

    fn control_command_input(&self, run: &WorkspaceRun, executable: String) -> CommandInput {
        CommandInput {
            provider: run.provider,
            executable,
            prompt: String::new(),
            model: run.model.clone(),
            mode: run.mode,
            permission: run.permission,
            instructions: run.instructions.clone(),
            working_directory: run.working_directory.clone(),
            additional_directories: if run.remote.is_some() {
                vec![]
            } else {
                super::session_projects::SessionProjects::existing(&run.extra_projects)
            },
            resume_session_id: run.provider_session_id.clone(),
            fork_session: false,
            resume_at: None,
            pending_rollback: None,
            account_environment: (self.hooks.account_environment)(&run.profile_id),
            run_id: run.id.to_string(),
            profile_id: run.profile_id.clone(),
            bridge: (self.hooks.bridge)(),
            effort: run.effort.clone(),
            tool_search: None,
            tuning: super::tuning::AppliedTuning::default(),
            omit_agent_credits: super::token_savings::omit_agent_credits(),
            custom_agent: if run.provider == RunProvider::Acp {
                super::custom_agents::CustomAgents::agent_for(&run.profile_id)
            } else {
                None
            },
            mcp_app_contexts: vec![],
        }
    }

    // MARK: MCP Apps (`WorkspaceManager+McpApps` on the Mac, BR-42)

    fn take_mcp_app_contexts_locked(s: &mut Inner, id: Uuid) -> Vec<(String, String)> {
        let Some(contexts) = s.mcp_app_contexts.remove(&id) else {
            return vec![];
        };
        contexts.into_iter().map(|(k, v)| (format!("mcp_app_{k}"), v)).collect()
    }

    /// Sets or clears what an MCP app wants the agent to know on its next turn.
    pub fn mcp_app_set_context(&self, id: Uuid, key: String, text: Option<String>) {
        let mut s = self.lock();
        match text.filter(|t| !t.trim().is_empty()) {
            Some(value) => {
                s.mcp_app_contexts.entry(id).or_default().insert(key, value);
            }
            None => {
                if let Some(map) = s.mcp_app_contexts.get_mut(&id) {
                    map.remove(&key);
                    if map.is_empty() {
                        s.mcp_app_contexts.remove(&id);
                    }
                }
            }
        }
    }

    /// Sends a user-confirmed message from an MCP app to the session: immediately if idle, else queued.
    pub fn mcp_app_send_message(self: &Arc<Self>, id: Uuid, text: String) -> Result<(), String> {
        let can_send_now = {
            let s = self.lock();
            let Some(run) = s.runs.iter().find(|r| r.id == id) else {
                return Err(tr(
                    "De sessie is gestopt; stuur een bericht om hem weer te starten.",
                    "The session has stopped; send a message to start it again.",
                )
                .into());
            };
            run.can_continue() && !run.status.is_active() && !s.has_active_driver(id)
        };
        if can_send_now {
            self.send(id, &text)
        } else {
            self.enqueue(id, &text);
            Ok(())
        }
    }

    /// Reads a saved MCP app HTML page belonging to `id`, refusing paths outside the session's `mcp_apps/<id>` folder.
    pub fn mcp_app_read_html(&self, id: Uuid, file: &str) -> Result<String, String> {
        let folder = self.store.mcp_app_folder(id);
        let canon_folder = std::fs::canonicalize(&folder).map_err(|e| e.to_string())?;
        let canon_file = std::fs::canonicalize(file).map_err(|e| e.to_string())?;
        if !canon_file.starts_with(&canon_folder) {
            return Err("Invalid MCP app path.".into());
        }
        std::fs::read_to_string(&canon_file).map_err(|e| e.to_string())
    }

    /// Sends a JSON-RPC request for an MCP app through Codex: live running process first, then short-lived
    /// `IdleCodexControl` resumed on the session's thread when idle.
    async fn send_codex_mcp_request(self: &Arc<Self>, id: Uuid, method: &str, params: Value, timeout: Duration) -> Result<Value, String> {
        // 1. Try the live Codex app-server driver if a turn is currently running.
        let live_rx = {
            let (tx, rx) = tokio::sync::oneshot::channel();
            let req_id = format!("nook-app-{}", &Uuid::new_v4().to_string()[..8]);
            let mut s = self.lock();
            let sent = if let Some(proc) = s.processes.get_mut(&id) {
                let input = proc.input.clone();
                if let (Some(input), Some(lines)) =
                    (input, proc.driver.as_mut().and_then(|d| d.mcp_app_request(&req_id, method, params.clone())))
                {
                    s.control_replies.insert(req_id.clone(), tx);
                    lines.into_iter().all(|l| input.send(Input::Line(l)).is_ok())
                } else {
                    false
                }
            } else {
                false
            };
            if sent {
                Some((req_id, rx))
            } else {
                s.control_replies.remove(&req_id);
                None
            }
        };
        if let Some((req_id, rx)) = live_rx {
            return match tokio::time::timeout(timeout, rx).await {
                Ok(Ok((Some(resp), None))) => Ok(resp),
                Ok(Ok((_, Some(err)))) => Err(err),
                Ok(Ok((None, None))) => Ok(serde_json::json!({})),
                Ok(Err(_)) => Err(tr(
                    "De sessie is gestopt; stuur een bericht om hem weer te starten.",
                    "The session has stopped; send a message to start it again.",
                )
                .into()),
                Err(_) => {
                    self.lock().control_replies.remove(&req_id);
                    Err(tr("De server antwoordde niet op tijd.", "The server did not answer in time.").into())
                }
            };
        }

        // 2. Fallback: open a short-lived `codex app-server` resumed on the session's thread (for Codex sessions).
        let run = self.run(id).ok_or_else(|| {
            tr(
                "De sessie is gestopt; stuur een bericht om hem weer te starten.",
                "The session has stopped; send a message to start it again.",
            )
            .to_string()
        })?;
        if run.provider != RunProvider::Codex {
            return Err(tr(
                "Deze agent laat apps geen tools of bronnen van de server gebruiken.",
                "This agent does not let apps use the server's tools or resources.",
            )
            .into());
        }
        let executable = (self.hooks.executable)(RunProvider::Codex).ok_or_else(|| {
            tr(
                "De sessie is gestopt; stuur een bericht om hem weer te starten.",
                "The session has stopped; send a message to start it again.",
            )
            .to_string()
        })?;
        let input = self.control_command_input(&run, executable);
        let mut proc = IdleCodexControl::spawn(&input).await.map_err(|_| {
            tr(
                "De sessie is gestopt; stuur een bericht om hem weer te starten.",
                "The session has stopped; send a message to start it again.",
            )
            .to_string()
        })?;
        let thread = proc.thread_id.clone().ok_or_else(|| {
            tr(
                "De sessie is gestopt; stuur een bericht om hem weer te starten.",
                "The session has stopped; send a message to start it again.",
            )
            .to_string()
        })?;
        let mut req_params = params;
        if let Some(obj) = req_params.as_object_mut() {
            obj.entry("threadId".to_string()).or_insert_with(|| serde_json::json!(thread));
        }
        match proc.request(method, req_params, timeout).await {
            Ok((Some(resp), None)) => Ok(resp),
            Ok((_, Some(err))) => Err(err),
            Ok((None, None)) => Ok(serde_json::json!({})),
            Err(_) => Err(tr("De server antwoordde niet op tijd.", "The server did not answer in time.").into()),
        }
    }

    /// Reads an MCP app's page through Codex (`mcpServer/resource/read`), saves it with its Content-Security-Policy,
    /// and puts its reference on the matching tool call event. Any failure leaves a plain tool row.
    #[allow(clippy::too_many_arguments)]
    async fn capture_mcp_app(
        self: &Arc<Self>,
        id: Uuid,
        call_id: String,
        server: String,
        tool: String,
        arguments: Option<String>,
        result: Option<String>,
        resource_uri: String,
    ) {
        let Ok(resp) = self
            .send_codex_mcp_request(
                id,
                "mcpServer/resource/read",
                serde_json::json!({"server": server, "uri": resource_uri}),
                Duration::from_secs(20),
            )
            .await
        else {
            return;
        };
        let Some(contents) = resp.get("contents").and_then(Value::as_array) else { return };
        let Some(doc) = super::mcp_apps::document(contents, &resource_uri) else { return };

        let folder = self.store.mcp_app_folder(id);
        let file = folder.join(format!("{}.html", Uuid::new_v4().to_string().to_lowercase()));
        let html = super::mcp_apps::prepared(&doc.html, doc.csp.as_ref());
        let file_for_write = file.clone();
        let saved = tokio::task::spawn_blocking(move || -> std::io::Result<()> {
            std::fs::create_dir_all(&folder)?;
            crate::paths::restrict(&folder, 0o700);
            crate::paths::write_atomic(&file_for_write, html.as_bytes())
        })
        .await
        .ok()
        .is_some_and(|r| r.is_ok());
        if !saved {
            return;
        }

        let reference = super::mcp_apps::McpAppReference {
            file: Some(file.to_string_lossy().into_owned()),
            server: Some(server),
            tool,
            resource_uri,
            csp: doc.csp,
            permissions: doc.permissions,
            prefers_border: doc.prefers_border,
            arguments,
            result,
        };

        let mut out = Out::default();
        let updated = {
            let mut s = self.lock();
            Self::load_timeline(&self.store, &mut s, id);
            let event_id = s.turns.get(&id).and_then(|t| t.tool_events.get(&call_id).copied()).or_else(|| {
                s.events.get(&id).and_then(|list| list.iter().rev().find(|e| e.call_id.as_deref() == Some(call_id.as_str())).map(|e| e.id))
            });
            if let Some(event_id) = event_id {
                Self::mutate(&mut s, id, event_id, &mut out, |e| {
                    let existing = e.output.as_deref().map(super::mcp_apps::stripped).unwrap_or_default();
                    e.output = Some(super::mcp_apps::encode_app(&reference, &existing));
                });
                true
            } else {
                false
            }
        };
        if updated {
            self.emit(out);
            self.flush();
        } else {
            let _ = std::fs::remove_file(&file);
        }
    }

    /// Queries Codex for whether an MCP app may call `server`/`name` and whether it is read-only.
    pub async fn mcp_app_tool_info(
        self: &Arc<Self>,
        id: Uuid,
        server: String,
        name: String,
    ) -> Result<super::mcp_apps::McpAppToolInfo, String> {
        let resp = self
            .send_codex_mcp_request(
                id,
                "mcpServerStatus/list",
                serde_json::json!({"serverName": server, "detail": "toolsAndAuthOnly"}),
                Duration::from_secs(30),
            )
            .await?;
        Ok(super::mcp_apps::parse_tool_info(&resp, &server, &name))
    }

    /// Calls a server tool on behalf of an MCP app through Codex (`mcpServer/tool/call`).
    /// Re-checks `callable_by_app` server-side so hidden tools are always refused.
    pub async fn mcp_app_call_tool(self: &Arc<Self>, id: Uuid, server: String, name: String, arguments: Value) -> Result<Value, String> {
        let info = self.mcp_app_tool_info(id, server.clone(), name.clone()).await?;
        if !info.callable {
            return Err(trf("De app mag de tool {name} niet aanroepen.", "The app may not call the tool {name}.", &[("name", &name)]));
        }
        let resp = self
            .send_codex_mcp_request(
                id,
                "mcpServer/tool/call",
                serde_json::json!({"server": server, "tool": name, "arguments": arguments}),
                Duration::from_secs(120),
            )
            .await?;
        Ok(super::mcp_apps::normalized_tool_result(&resp))
    }

    /// Reads an MCP server resource on behalf of an MCP app through Codex (`mcpServer/resource/read`).
    pub async fn mcp_app_read_resource(self: &Arc<Self>, id: Uuid, server: String, uri: String) -> Result<Value, String> {
        let resp = self
            .send_codex_mcp_request(
                id,
                "mcpServer/resource/read",
                serde_json::json!({"server": server, "uri": uri}),
                Duration::from_secs(30),
            )
            .await?;
        Ok(serde_json::json!({"contents": resp.get("contents").cloned().unwrap_or_else(|| serde_json::json!([]))}))
    }

    async fn send_live_claude_control(
        &self,
        id: Uuid,
        make: impl FnOnce(&str) -> String,
    ) -> Option<Result<(Option<Value>, Option<String>), String>> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
        let sent = {
            let mut s = self.lock();
            if let Some(input) = s.processes.get(&id).and_then(|p| p.input.clone()) {
                s.control_replies.insert(req_id.clone(), tx);
                input.send(Input::Line(make(&req_id))).is_ok()
            } else {
                false
            }
        };
        if !sent {
            self.lock().control_replies.remove(&req_id);
            return None;
        }
        let reply = match tokio::time::timeout(Duration::from_secs(30), rx).await {
            Ok(Ok(pair)) => Ok(pair),
            Ok(Err(_)) => Err(tr("de agent draait niet", "the agent is not running").into()),
            Err(_) => {
                self.lock().control_replies.remove(&req_id);
                Err(tr("de agent gaf geen inlogpagina", "the agent gave no sign-in page").into())
            }
        };
        Some(reply)
    }

    async fn send_live_codex_sign_in(&self, id: Uuid, server: &str) -> Option<Result<(Option<Value>, Option<String>), String>> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
        let sent = {
            let mut s = self.lock();
            if let Some(proc) = s.processes.get_mut(&id) {
                let input = proc.input.clone();
                if let (Some(input), Some(lines)) = (input, proc.driver.as_mut().and_then(|d| d.sign_in_connector(&req_id, server))) {
                    s.control_replies.insert(req_id.clone(), tx);
                    lines.into_iter().all(|l| input.send(Input::Line(l)).is_ok())
                } else {
                    false
                }
            } else {
                false
            }
        };
        if !sent {
            self.lock().control_replies.remove(&req_id);
            return None;
        }
        let reply = match tokio::time::timeout(Duration::from_secs(30), rx).await {
            Ok(Ok(pair)) => Ok(pair),
            Ok(Err(_)) => Err(tr("de agent draait niet", "the agent is not running").into()),
            Err(_) => {
                self.lock().control_replies.remove(&req_id);
                Err(tr("de agent gaf geen inlogpagina", "the agent gave no sign-in page").into())
            }
        };
        Some(reply)
    }

    async fn send_live_codex_check(&self, id: Uuid) -> Option<Vec<String>> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
        let sent = {
            let mut s = self.lock();
            if let Some(proc) = s.processes.get_mut(&id) {
                let input = proc.input.clone();
                if let (Some(input), Some(lines)) = (input, proc.driver.as_mut().and_then(|d| d.check_connectors(&req_id))) {
                    s.control_replies.insert(req_id.clone(), tx);
                    lines.into_iter().all(|l| input.send(Input::Line(l)).is_ok())
                } else {
                    false
                }
            } else {
                false
            }
        };
        if !sent {
            self.lock().control_replies.remove(&req_id);
            return None;
        }
        let result = tokio::time::timeout(Duration::from_secs(30), rx).await.ok().and_then(Result::ok);
        self.lock().control_replies.remove(&req_id);
        let (Some(resp), None) = result? else { return None };
        let names = super::connector_sign_in::parse_codex_needs_auth(&resp);
        self.note_connectors_needing_sign_in(id, names.clone());
        Some(names)
    }

    async fn sign_in_claude_connector(
        self: &Arc<Self>,
        id: Uuid,
        run: &WorkspaceRun,
        name: String,
        open_url: Arc<dyn Fn(&str) + Send + Sync>,
        wait_limit: Duration,
        poll_interval: Duration,
    ) {
        let mut idle: Option<IdleClaudeControl> = None;
        let reply = if let Some(live) = self.send_live_claude_control(id, |req| parsers::claude_mcp_authenticate(req, &name)).await {
            live
        } else {
            let Some(executable) = (self.hooks.executable)(RunProvider::Claude) else {
                self.connector_sign_in_failed(id, &name, tr("de agent draait niet", "the agent is not running").into(), false, None).await;
                return;
            };
            let input = self.control_command_input(run, executable);
            match IdleClaudeControl::spawn(&input) {
                Ok(mut proc) => {
                    let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
                    let res = proc.request(&req_id, &parsers::claude_mcp_authenticate(&req_id, &name), Duration::from_secs(30)).await;
                    idle = Some(proc);
                    res
                }
                Err(_) => Err(tr("de agent draait niet", "the agent is not running").into()),
            }
        };

        let (response, error) = match reply {
            Ok(pair) => pair,
            Err(message) => {
                self.connector_sign_in_failed(id, &name, message, false, None).await;
                return;
            }
        };
        let auth_url = response
            .as_ref()
            .and_then(|v| v.get("authUrl"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|u| u.starts_with("https://") || u.starts_with("http://"))
            .map(str::to_string);
        if error.is_some() || auth_url.is_none() {
            let recheck = error.is_some();
            let reason = error.unwrap_or_else(|| tr("de agent gaf geen inlogpagina", "the agent gave no sign-in page").into());
            let mut idle_for_recheck = idle;
            let rechecked = if recheck { self.check_claude_connectors(id, idle_for_recheck.as_mut()).await } else { None };
            self.connector_sign_in_failed(id, &name, reason, false, rechecked).await;
            return;
        }
        let link = auth_url.unwrap();
        // A claude.ai connector is connected externally: Claude Code learns of it when it reconnects.
        let reconnects = response.as_ref().and_then(|v| v.get("callbackExpected")).and_then(Value::as_bool) != Some(true);
        open_url(&link);
        self.wait_for_claude_connector(id, name, reconnects, idle, wait_limit, poll_interval);
    }

    fn wait_for_claude_connector(
        self: &Arc<Self>,
        id: Uuid,
        name: String,
        reconnects: bool,
        mut idle: Option<IdleClaudeControl>,
        wait_limit: Duration,
        poll_interval: Duration,
    ) {
        self.set_connector_waiting(id, &name, true);
        let manager = self.clone();
        let server = name.clone();
        let rounds = (wait_limit.as_millis() / poll_interval.as_millis().max(1)).max(1) as u64;
        let _guard = self.runtime.enter();
        let handle = self
            .runtime
            .spawn(async move {
                for _ in 0..rounds {
                    tokio::time::sleep(poll_interval).await;
                    let still_waiting =
                        manager.lock().connector_sign_ins.get(&id).is_some_and(|list| list.iter().any(|c| c.name == server && c.waiting));
                    if !still_waiting {
                        return;
                    }
                    if reconnects {
                        if let Some(proc) = idle.as_mut() {
                            let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
                            let _ = proc.request(&req_id, &parsers::claude_mcp_reconnect(&req_id, &server), Duration::from_secs(15)).await;
                        } else {
                            let _ = manager.send_live_claude_control(id, |req| parsers::claude_mcp_reconnect(req, &server)).await;
                        }
                    }
                    let _ = manager.check_claude_connectors(id, idle.as_mut()).await;
                }
                manager.set_connector_waiting(id, &server, false);
                if let Some(checks) = manager.lock().connector_checks.get_mut(&id) {
                    checks.remove(&server);
                }
            })
            .abort_handle();
        let mut s = self.lock();
        let entry = s.connector_checks.entry(id).or_default();
        if let Some(prev) = entry.insert(name, handle) {
            prev.abort();
        }
    }

    async fn check_claude_connectors(&self, id: Uuid, idle: Option<&mut IdleClaudeControl>) -> Option<Vec<String>> {
        let reply = if let Some(proc) = idle {
            let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
            proc.request(&req_id, &parsers::claude_mcp_status(&req_id), Duration::from_secs(15)).await.ok()
        } else if let Some(live) = self.send_live_claude_control(id, parsers::claude_mcp_status).await {
            live.ok()
        } else {
            let run = self.run(id)?;
            let executable = (self.hooks.executable)(RunProvider::Claude)?;
            let input = self.control_command_input(&run, executable);
            let mut proc = IdleClaudeControl::spawn(&input).ok()?;
            let req_id = format!("nook-mcp-{}", &Uuid::new_v4().to_string()[..8]);
            proc.request(&req_id, &parsers::claude_mcp_status(&req_id), Duration::from_secs(15)).await.ok()
        };
        let (Some(resp), None) = reply? else { return None };
        let rows = resp.get("mcpServers")?;
        let names = super::connector_sign_in::parse_claude_needs_auth(rows);
        self.note_connectors_needing_sign_in(id, names.clone());
        Some(names)
    }

    async fn sign_in_codex_connector(
        self: &Arc<Self>,
        id: Uuid,
        run: &WorkspaceRun,
        name: String,
        open_url: Arc<dyn Fn(&str) + Send + Sync>,
        wait_limit: Duration,
        poll_interval: Duration,
    ) {
        let mut idle: Option<IdleCodexControl> = None;
        let reply = if let Some(live) = self.send_live_codex_sign_in(id, &name).await {
            live
        } else {
            let Some(executable) = (self.hooks.executable)(RunProvider::Codex) else {
                self.connector_sign_in_failed(id, &name, tr("de agent draait niet", "the agent is not running").into(), false, None).await;
                return;
            };
            let input = self.control_command_input(run, executable);
            match IdleCodexControl::spawn(&input).await {
                Ok(mut proc) => {
                    let res = proc.request("mcpServer/oauth/login", serde_json::json!({"name": name}), Duration::from_secs(30)).await;
                    idle = Some(proc);
                    res
                }
                Err(_) => Err(tr("de agent draait niet", "the agent is not running").into()),
            }
        };

        let (response, error) = match reply {
            Ok(pair) => pair,
            Err(message) => {
                self.connector_sign_in_failed(id, &name, message, false, None).await;
                return;
            }
        };
        let auth_url = response
            .as_ref()
            .and_then(|v| v.get("authorizationUrl"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|u| u.starts_with("https://") || u.starts_with("http://"))
            .map(str::to_string);
        if error.is_some() || auth_url.is_none() {
            let recheck = error.is_some();
            let reason = error.unwrap_or_else(|| tr("de agent gaf geen inlogpagina", "the agent gave no sign-in page").into());
            let mut idle_for_recheck = idle;
            let rechecked = if recheck { self.check_codex_connectors(id, idle_for_recheck.as_mut()).await } else { None };
            self.connector_sign_in_failed(id, &name, reason, false, rechecked).await;
            return;
        }
        let link = auth_url.unwrap();
        open_url(&link);
        self.wait_for_codex_connector(id, name, idle, wait_limit, poll_interval);
    }

    fn wait_for_codex_connector(
        self: &Arc<Self>,
        id: Uuid,
        name: String,
        mut idle: Option<IdleCodexControl>,
        wait_limit: Duration,
        poll_interval: Duration,
    ) {
        self.set_connector_waiting(id, &name, true);
        let manager = self.clone();
        let server = name.clone();
        let rounds = (wait_limit.as_millis() / poll_interval.as_millis().max(1)).max(1) as u64;
        let _guard = self.runtime.enter();
        let handle = self
            .runtime
            .spawn(async move {
                for _ in 0..rounds {
                    tokio::time::sleep(poll_interval).await;
                    let still_waiting =
                        manager.lock().connector_sign_ins.get(&id).is_some_and(|list| list.iter().any(|c| c.name == server && c.waiting));
                    if !still_waiting {
                        return;
                    }
                    let _ = manager.check_codex_connectors(id, idle.as_mut()).await;
                }
                manager.set_connector_waiting(id, &server, false);
                if let Some(checks) = manager.lock().connector_checks.get_mut(&id) {
                    checks.remove(&server);
                }
            })
            .abort_handle();
        let mut s = self.lock();
        let entry = s.connector_checks.entry(id).or_default();
        if let Some(prev) = entry.insert(name, handle) {
            prev.abort();
        }
    }

    async fn check_codex_connectors(&self, id: Uuid, idle: Option<&mut IdleCodexControl>) -> Option<Vec<String>> {
        if let Some(proc) = idle {
            let thread = proc.thread_id.clone()?;
            let (Some(resp), None) = proc
                .request(
                    "mcpServerStatus/list",
                    serde_json::json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
                    Duration::from_secs(15),
                )
                .await
                .ok()?
            else {
                return None;
            };
            let names = super::connector_sign_in::parse_codex_needs_auth(&resp);
            self.note_connectors_needing_sign_in(id, names.clone());
            return Some(names);
        }
        if let Some(names) = self.send_live_codex_check(id).await {
            return Some(names);
        }
        let run = self.run(id)?;
        let executable = (self.hooks.executable)(RunProvider::Codex)?;
        let input = self.control_command_input(&run, executable);
        let mut proc = IdleCodexControl::spawn(&input).await.ok()?;
        let thread = proc.thread_id.clone()?;
        let (Some(resp), None) = proc
            .request("mcpServerStatus/list", serde_json::json!({"threadId": thread, "detail": "toolsAndAuthOnly"}), Duration::from_secs(15))
            .await
            .ok()?
        else {
            return None;
        };
        let names = super::connector_sign_in::parse_codex_needs_auth(&resp);
        self.note_connectors_needing_sign_in(id, names.clone());
        Some(names)
    }

    async fn connector_sign_in_failed(&self, id: Uuid, name: &str, error: String, _recheck: bool, rechecked_names: Option<Vec<String>>) {
        self.set_connector_waiting(id, name, false);
        let title = super::connector_sign_in::connector_title(name);
        let event = if let Some(names) = rechecked_names.filter(|list| !list.iter().any(|n| n == name)) {
            let _ = names;
            RunEvent::new(
                EventKind::System,
                trf(
                    "{title} hoeft niet meer: de agent heeft deze connector niet meer, of een andere connector doet hetzelfde.",
                    "{title} is no longer needed: the agent dropped this connector, or another connector covers the same service.",
                    &[("title", &title)],
                ),
            )
        } else {
            RunEvent::new(
                EventKind::Error,
                trf(
                    "Inloggen bij {title} lukte niet: {error}",
                    "Signing in to {title} did not work: {error}",
                    &[("title", &title), ("error", &error)],
                ),
            )
        };
        let mut out = Out::default();
        if self.run(id).is_some() {
            Self::append(&mut self.lock(), id, event, &mut out);
            self.emit(out);
        }
    }

    pub fn git(&self) -> Option<&Git> {
        self.git.as_ref()
    }

    /// Haalt de worktree van een sessie weg. Nooit terwijl de sessie loopt; niet-vastgelegd werk vraagt `force`.
    pub fn remove_worktree(self: &Arc<Self>, id: Uuid, force: bool) -> Result<(), String> {
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        let (Some(path), Some(repo)) = (run.worktree_path.clone(), run.repo_root.clone()) else { return Ok(()) };
        self.remove_worktree_at(&repo, &path, force)
    }

    /// Haalt een worktree weg die bij geen actieve sessie hoort (vanuit het overzicht).
    pub fn remove_worktree_at(self: &Arc<Self>, repo: &str, path: &str, force: bool) -> Result<(), String> {
        let git = self.git.as_ref().ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        let target = paths::normalize(path);
        {
            let s = self.lock();
            if s.runs
                .iter()
                .any(|r| (r.status.is_active() || s.has_active_driver(r.id)) && paths::normalize(&r.working_directory) == target)
            {
                return Err(tr(
                    "Er werkt nog een sessie in deze worktree. Stop die eerst.",
                    "A session still works in this worktree. Stop it first.",
                )
                .into());
            }
        }
        git.remove_worktree(repo, path, force).map_err(|e| e.0)?;
        let mut out = Out::default();
        {
            let mut s = self.lock();
            let ids: Vec<Uuid> = s.runs.iter().filter(|r| paths::normalize(&r.working_directory) == target).map(|r| r.id).collect();
            for id in ids {
                Self::append(
                    &mut s,
                    id,
                    RunEvent::new(
                        EventKind::System,
                        trf("Worktree verwijderd: {path}", "Worktree removed: {path}", &[("path", &crate::agents::tilde(path))]),
                    ),
                    &mut out,
                );
                Self::update(&mut s, id, |r| r.status_detail = Some("worktreeRemoved".into()));
                s.git.remove(&id);
            }
        }
        out.push(ManagerEvent::Changed);
        self.emit(out);
        self.refresh_worktrees();
        Ok(())
    }

    /// Alle worktrees van repositories met sessies, met de sessies erbij en hun wijzigingen.
    pub fn refresh_worktrees(self: &Arc<Self>) {
        let Some(git) = self.git.clone() else { return };
        let runs = self.runs();
        let manager = self.clone();
        self.runtime.spawn_blocking(move || {
            let mut repos: Vec<String> = runs.iter().filter_map(|r| r.repo_root.clone()).collect();
            repos.sort();
            repos.dedup();
            let mut rows = vec![];
            for repo in repos.iter().filter(|r| Path::new(r).exists()) {
                let Ok(list) = git.worktrees(repo) else { continue };
                for w in list {
                    let path = paths::normalize(&w.path);
                    let linked: Vec<&WorkspaceRun> = runs.iter().filter(|r| paths::normalize(&r.working_directory) == path).collect();
                    // De hoofdmap alleen als er een sessie in werkt.
                    if w.is_main && linked.is_empty() {
                        continue;
                    }
                    let mut row = WorktreeRow {
                        repo_root: repo.clone(),
                        worktree: w.clone(),
                        run_ids: linked.iter().map(|r| r.id).collect(),
                        changed_files: None,
                        ahead: None,
                        behind: None,
                        base_branch: linked.iter().find_map(|r| r.base_branch.clone()),
                    };
                    if Path::new(&w.path).exists() {
                        row.changed_files = git.changed_file_count(&w.path);
                        if let Some(base) = &row.base_branch {
                            if let Some((a, b)) = git.divergence(&w.path, base) {
                                row.ahead = Some(a);
                                row.behind = Some(b);
                            }
                        }
                    }
                    rows.push(row);
                }
            }
            manager.lock().worktrees = rows;
            manager.emit(Out(vec![ManagerEvent::Changed]));
        });
    }

    fn conversation_mark(run: &WorkspaceRun) -> Option<ConversationMark> {
        if !rollback::can_roll_back(run.provider) {
            return None;
        }
        Some(run.conversation.as_ref().map_or_else(ConversationMark::empty, ConversationLog::mark))
    }

    fn note_conversation_turn(s: &mut Inner, id: Uuid, turn_id: Option<&str>) {
        Self::update(s, id, |r| {
            if !rollback::can_roll_back(r.provider) {
                return;
            }
            let session = r.provider_session_id.clone();
            let log = r.conversation.get_or_insert_with(|| ConversationLog::new(None, r.provider));
            if let Some(sid) = session.as_deref() {
                log.note_session(sid, r.provider);
            }
            log.start_turn(turn_id);
        });
    }

    fn note_conversation_head(s: &mut Inner, id: Uuid, uuid: &str) {
        Self::update(s, id, |r| {
            if r.provider != RunProvider::Claude {
                return;
            }
            let session = r.provider_session_id.clone();
            let log = r.conversation.get_or_insert_with(|| ConversationLog::new(None, r.provider));
            if let Some(sid) = session.as_deref() {
                log.note_session(sid, r.provider);
            }
            log.note_head(uuid);
        });
    }

    fn mark_conversation_inexact(s: &mut Inner, id: Uuid) {
        Self::update(s, id, |r| {
            if !rollback::can_roll_back(r.provider) {
                return;
            }
            let log = r.conversation.get_or_insert_with(|| ConversationLog::new(None, r.provider));
            log.exact = false;
        });
    }

    fn plan_for(run: &WorkspaceRun, mark: Option<&ConversationMark>) -> Plan {
        rollback::plan(run.provider, mark, run.conversation.as_ref(), run.provider_session_id.as_deref())
    }

    /// Bestanden kunnen terug naar hoe ze waren vóór een bericht: een worktree-sessie die niets doet, alleen in zijn map.
    pub fn can_revert(&self, id: Uuid, before: DateTime<Utc>) -> bool {
        let s = self.lock();
        let Some(run) = s.runs.iter().find(|r| r.id == id) else { return false };
        run.isolation == IsolationMode::Worktree
            && !run.status.is_active()
            && !s.has_active_driver(id)
            && run.checkpoints.iter().any(|c| c.date <= before && !c.r#ref.is_empty())
            && Self::active_sharing(&s, &run.working_directory, Some(id)).is_none()
    }

    /// Whether the agent's conversation itself can be rolled back to before `before` (AG-62).
    pub fn can_rollback_conversation(&self, id: Uuid, before: DateTime<Utc>) -> bool {
        let s = self.lock();
        let Some(run) = s.runs.iter().find(|r| r.id == id) else { return false };
        !run.status.is_active()
            && !s.has_active_driver(id)
            && run
                .checkpoints
                .iter()
                .rev()
                .find(|c| c.date <= before && c.conversation.is_some())
                .is_some_and(|c| !matches!(Self::plan_for(run, c.conversation.as_ref()), Plan::Unavailable))
    }

    /// Whether the user can edit from a message at `before` ("Edit from here").
    pub fn can_edit_from_here(&self, id: Uuid, before: DateTime<Utc>) -> bool {
        self.can_rollback_conversation(id, before)
    }

    fn apply_conversation_rollback(
        &self,
        s: &mut Inner,
        id: Uuid,
        checkpoint_index: usize,
        checkpoint: &RunCheckpoint,
        before: DateTime<Utc>,
        out: &mut Out,
    ) -> (bool, Vec<String>) {
        let mut rolled_back = false;
        let mut removed_refs = Vec::new();
        let planned = s.runs.iter().find(|r| r.id == id).map(|run| Self::plan_for(run, checkpoint.conversation.as_ref()));
        Self::update(s, id, |r| {
            if let Some(plan) = planned {
                match plan {
                    Plan::Unavailable => {}
                    Plan::Nothing => {
                        rolled_back = true;
                    }
                    Plan::Fresh => {
                        r.provider_session_id = None;
                        r.extra_projects_told = None;
                        r.pending_rollback = None;
                        if let (Some(log), Some(mark)) = (r.conversation.as_mut(), checkpoint.conversation.as_ref()) {
                            log.rewind(mark);
                        }
                        rolled_back = true;
                    }
                    Plan::Codex { .. } | Plan::ClaudeResume { .. } => {
                        r.pending_rollback = rollback::merge(r.pending_rollback.take(), &plan);
                        if let (Some(log), Some(mark)) = (r.conversation.as_mut(), checkpoint.conversation.as_ref()) {
                            log.rewind(mark);
                        }
                        rolled_back = true;
                    }
                }
            }
            let (kept, trimmed) = rollback::trim(&r.checkpoints, checkpoint_index);
            removed_refs = trimmed.into_iter().filter(|r| !r.is_empty()).collect();
            r.checkpoints = kept;
        });
        if rolled_back {
            Self::load_timeline(&self.store, s, id);
            if let Some(events) = s.events.get_mut(&id) {
                let cutoff = checkpoint.date.min(before - chrono::Duration::nanoseconds(1));
                let ids = rollback::rolled_back_ids(events, cutoff);
                if !ids.is_empty() {
                    for e in events.iter_mut() {
                        if ids.contains(&e.id) {
                            e.rolled_back = Some(true);
                        }
                    }
                    s.dirty_events.insert(id);
                    out.push(ManagerEvent::Timeline(id));
                }
            }
        }
        out.push(ManagerEvent::Changed);
        (rolled_back, removed_refs)
    }

    pub fn revert_files(self: &Arc<Self>, id: Uuid, before: DateTime<Utc>) -> Result<(), String> {
        if !self.can_revert(id, before) {
            return Err(tr(
                "Terugzetten kan alleen bij een sessie in een eigen worktree die niet bezig is.",
                "Files can only be restored for a session in its own worktree that is not busy.",
            )
            .into());
        }
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        let (index, checkpoint) = run
            .checkpoints
            .iter()
            .enumerate()
            .rev()
            .find(|(_, c)| c.date <= before && !c.r#ref.is_empty())
            .map(|(i, c)| (i, c.clone()))
            .ok_or(tr("Geen eerder punt gevonden.", "No earlier point found."))?;
        let git = &self.git_for(&run).ok_or(tr("Git is niet gevonden.", "Git was not found."))?;
        git.restore(&run.working_directory, &checkpoint.r#ref).map_err(|e| e.0)?;
        let mut out = Out::default();
        let removed_refs = {
            let mut s = self.lock();
            let (rolled_back, removed_refs) = self.apply_conversation_rollback(&mut s, id, index, &checkpoint, before, &mut out);
            let note = if rolled_back {
                tr(
                    "Bestanden en gesprek teruggezet naar een eerder punt. De agent weet niets meer van de latere berichten.",
                    "Files and conversation restored to an earlier point. The agent no longer remembers the later messages.",
                )
            } else {
                tr("Bestanden teruggezet naar een eerder punt.", "Files restored to an earlier point.")
            };
            Self::append(&mut s, id, RunEvent::new(EventKind::System, note), &mut out);
            removed_refs
        };
        if !removed_refs.is_empty() {
            git.remove_checkpoint_refs(&run.working_directory, &removed_refs);
        }
        self.emit(out);
        self.refresh_git(id);
        Ok(())
    }

    /// Rewinds the conversation to before a user message ("Edit from here"), optionally restoring files too.
    pub fn edit_from_here(self: &Arc<Self>, id: Uuid, before: DateTime<Utc>, reverting_files: bool) -> Result<(), String> {
        if reverting_files {
            return self.revert_files(id, before);
        }
        if !self.can_edit_from_here(id, before) {
            return Err(tr("Deze sessie kan niet terug tot vóór dit bericht.", "This session can't go back to before this message.").into());
        }
        let run = self.run(id).ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
        let (index, checkpoint) = run
            .checkpoints
            .iter()
            .enumerate()
            .rev()
            .find(|(_, c)| c.date <= before && !matches!(Self::plan_for(&run, c.conversation.as_ref()), Plan::Unavailable))
            .map(|(i, c)| (i, c.clone()))
            .ok_or(tr("Geen eerder punt gevonden.", "No earlier point found."))?;
        let mut out = Out::default();
        let removed_refs = {
            let mut s = self.lock();
            let (_, removed_refs) = self.apply_conversation_rollback(&mut s, id, index, &checkpoint, before, &mut out);
            Self::append(
                &mut s,
                id,
                RunEvent::new(
                    EventKind::System,
                    tr(
                        "Teruggegaan tot vóór je bericht. De bestanden zijn gebleven zoals ze waren.",
                        "Went back to before your message. The files stayed as they were.",
                    ),
                ),
                &mut out,
            );
            removed_refs
        };
        if !removed_refs.is_empty() {
            if let Some(git) = self.git_for(&run) {
                git.remove_checkpoint_refs(&run.working_directory, &removed_refs);
            }
        }
        self.emit(out);
        Ok(())
    }

    // MARK: Opslaan

    /// Schrijft weg wat veranderde. De app roept dit elke seconde aan.
    pub fn flush(&self) {
        let (runs, events, queues) = {
            let mut s = self.lock();
            let runs = std::mem::take(&mut s.dirty_runs).then(|| s.runs.clone());
            let ids: Vec<Uuid> = s.dirty_events.drain().collect();
            // Only the part that is saved is copied under the lock, not a long session's whole timeline.
            let events: Vec<(Uuid, Vec<RunEvent>)> = ids
                .into_iter()
                .filter_map(|id| s.events.get(&id).map(|e| (id, e[e.len().saturating_sub(EVENT_LIMIT)..].to_vec())))
                .collect();
            let queues = std::mem::take(&mut s.dirty_queues).then(|| s.queues.clone());
            (runs, events, queues)
        };
        if let Some(r) = runs {
            let _ = self.store.save_runs(&r);
        }
        for (id, e) in events {
            let _ = self.store.save_events(id, &e);
        }
        if let Some(q) = queues {
            self.store.save_queues(&q);
        }
    }

    /// What waits on you in a session, saved with it (`RestartRequests`): the questions come back after a restart.
    fn sync_waiting(s: &mut Inner, id: Uuid) {
        let asked: Vec<super::restart::SavedQuestion> = s
            .questions
            .get(&id)
            .into_iter()
            .flatten()
            .filter(|q| q.items.iter().any(|i| !i.question.is_empty() || !i.options.is_empty()))
            .map(|q| super::restart::SavedQuestion { id: q.id.clone(), items: q.items.clone(), created: q.created })
            .collect();
        let approvals: Vec<String> = s
            .approvals
            .get(&id)
            .into_iter()
            .flatten()
            .map(|p| {
                [p.tool.as_str(), p.summary.as_str()]
                    .iter()
                    .filter(|t| !t.is_empty())
                    .cloned()
                    .collect::<Vec<_>>()
                    .join(": ")
                    .chars()
                    .take(160)
                    .collect()
            })
            .collect();
        let changed = s.runs.iter().find(|r| r.id == id).is_some_and(|r| r.restart.questions != asked || r.restart.approvals != approvals);
        if changed {
            Self::update(s, id, |r| {
                r.restart.questions = asked;
                r.restart.approvals = approvals;
            });
        }
    }

    /// After a launch: the questions that waited come back to be answered as a message, and each approval that waited
    /// leaves a note that it expired (`restoreWaiting`).
    fn restore_waiting(self: &Arc<Self>) {
        let mut out = Out::default();
        {
            let mut s = self.lock();
            let ids: Vec<Uuid> =
                s.runs.iter().filter(|r| !r.restart.questions.is_empty() || !r.restart.approvals.is_empty()).map(|r| r.id).collect();
            for id in ids {
                let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { continue };
                for q in &run.restart.questions {
                    let pending = PendingQuestion {
                        id: q.id.clone(),
                        run_id: id,
                        items: q.items.clone(),
                        input: Value::Null,
                        created: q.created,
                        restored: true,
                    };
                    let list = s.questions.entry(id).or_default();
                    if !list.iter().any(|p| p.id == pending.id) {
                        list.push(pending);
                    }
                }
                if !run.restart.approvals.is_empty() {
                    Self::load_timeline(&self.store, &mut s, id);
                    for summary in &run.restart.approvals {
                        let text = trf(
                            "Nook is opnieuw gestart, dus deze goedkeuring is verlopen: {summary}. Stuur een bericht om verder te gaan.",
                            "Nook restarted, so this approval expired: {summary}. Send a message to go on.",
                            &[("summary", summary)],
                        );
                        Self::append(&mut s, id, RunEvent::new(EventKind::System, text).with_tool("restart"), &mut out);
                    }
                    Self::update(&mut s, id, |r| r.restart.approvals.clear());
                }
            }
        }
        self.emit(out);
    }

    /// "Continue where you left off." once for each session that quitting or restarting Nook cut off, when
    /// `enabled` (Settings › Agents › Sessions › Continue after restart). `skip` holds the sessions you settled or
    /// snoozed. Only the first call after a launch does anything; what is not continued is not continued at a later one.
    pub fn continue_interrupted(self: &Arc<Self>, enabled: bool, skip: &HashSet<Uuid>) -> usize {
        let now = Utc::now();
        let mut go: Vec<(Uuid, bool)> = vec![];
        {
            let mut s = self.lock();
            if s.continued_after_launch {
                return 0;
            }
            s.continued_after_launch = true;
            let ids: Vec<Uuid> = s.runs.iter().map(|r| r.id).collect();
            for id in ids {
                let Some(run) = s.runs.iter().find(|r| r.id == id).cloned() else { continue };
                let waits = s.questions.get(&id).into_iter().flatten().any(|q| !q.restored);
                if super::restart::should_continue(&run, enabled, waits, skip.contains(&id), now) {
                    // A turn whose result was saved had finished; only its status was not saved yet. Sending it back to
                    // work would repeat what it did: it waits for you like any stopped session.
                    Self::load_timeline(&self.store, &mut s, id);
                    if super::restart::turn_ended(s.events.get(&id).map(Vec::as_slice).unwrap_or(&[])) {
                        Self::update(&mut s, id, |r| r.status_detail = None);
                        continue;
                    }
                    let chain = super::restart::chain_length(&run, now);
                    Self::update(&mut s, id, |r| {
                        r.restart.continuations = chain + 1;
                        r.restart.last_continued_at = Some(now);
                        // No longer "interrupted": a second launch before this turn ends must not continue it again.
                        r.status_detail = None;
                    });
                    go.push((id, true));
                }
            }
            // Only the first launch after the quit counts.
            for id in s.runs.iter().filter(|r| r.restart.stopped_by_quit).map(|r| r.id).collect::<Vec<_>>() {
                Self::update(&mut s, id, |r| r.restart.stopped_by_quit = false);
            }
            s.dirty_runs = true;
        }
        for (id, _) in &go {
            let note = tr("Nook is weer geopend: de sessie gaat verder.", "Nook opened again: the session continues.");
            {
                let mut out = Out::default();
                let mut s = self.lock();
                Self::append(&mut s, *id, RunEvent::new(EventKind::System, note), &mut out);
                drop(s);
                self.emit(out);
            }
            let _ = self.send(*id, super::restart::MESSAGE);
        }
        self.emit(Out(vec![ManagerEvent::Changed]));
        go.len()
    }

    /// Leaves a question that nothing waits for (asked before a restart) unanswered (`dismissQuestion`).
    pub fn dismiss_question(&self, run_id: Uuid, request_id: &str) {
        let mut s = self.lock();
        if !s.questions.get(&run_id).is_some_and(|l| l.iter().any(|q| q.id == request_id && q.restored)) {
            return;
        }
        if let Some(l) = s.questions.get_mut(&run_id) {
            l.retain(|q| q.id != request_id);
        }
        Self::sync_waiting(&mut s, run_id);
        drop(s);
        self.emit(Out(vec![ManagerEvent::QuestionGone(format!("runq:{run_id}:{request_id}")), ManagerEvent::Changed]));
    }

    /// Bij het afsluiten van Nook: lopende agents stoppen en erop wachten (`QuitShutdown`). Eerst een nette vraag om te
    /// stoppen, na de grace een SIGTERM, op één gedeelde deadline een kill: afsluiten duurt nooit langer dan die
    /// deadline, hoeveel agents er ook draaien. Wat de sessies bezighield (vragen) wordt bewaard, en de sessies die dit
    /// afbrak gaan na de volgende start verder als dat aan staat.
    pub fn shutdown(&self) {
        let release_pids: Vec<u32> = {
            let s = self.lock();
            s.processes.values().filter_map(|p| p.pid).chain(s.opencode_hosts.values().filter_map(|h| h.pid())).collect()
        };
        for pid in release_pids {
            self.notify_before_stop(Some(pid));
        }
        let cut: Vec<(Uuid, bool)> = {
            let mut s = self.lock();
            s.quitting = true;
            let cut: Vec<(Uuid, bool)> =
                s.runs.iter().filter(|r| r.status.is_active()).map(|r| (r.id, r.status == RunStatus::WaitingApproval)).collect();
            for (id, _) in &cut {
                Self::sync_waiting(&mut s, *id);
            }
            let ids: Vec<Uuid> = s.processes.keys().copied().collect();
            for id in ids {
                if let Some(t) = s.turns.get_mut(&id) {
                    t.stopping = true;
                }
                if let Some(p) = s.processes.get_mut(&id) {
                    if let Some(i) = &p.input {
                        let _ = i.send(Input::Close);
                    }
                    interrupt(p.pid);
                }
            }
            s.capacity.clear();
            for (_, handle) in s.prepare_tasks.drain() {
                handle.abort();
            }
            for (_, checks) in s.connector_checks.drain() {
                for (_, handle) in checks {
                    handle.abort();
                }
            }
            cut
        };
        self.script_approvals.cancel_all();
        self.shutdown_opencode_hosts();
        let running = self.lock().processes.len();
        let alive = || !self.lock().processes.is_empty();
        let pids = || -> Vec<Option<u32>> { self.lock().processes.values().map(|p| p.pid).collect() };
        let kill_all = || {
            let mut s = self.lock();
            for p in s.processes.values_mut() {
                if let Some(k) = p.kill.take() {
                    let _ = k.send(());
                }
            }
        };
        let outcome = super::restart::stop_all(
            running,
            super::restart::Timing::default(),
            || {},
            alive,
            || {
                for pid in pids() {
                    terminate(pid);
                }
                // Windows has no polite terminate: the process ends at the deadline.
            },
            kill_all,
            std::thread::sleep,
            std::time::Instant::now,
        );
        // The kill needs a moment to land before the state is saved.
        if outcome == super::restart::Outcome::Killed {
            for _ in 0..40 {
                if !alive() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        }
        {
            let mut s = self.lock();
            for (id, waiting) in cut {
                // Stopped by the quit (or still active): "interrupted", unless its turn really ended meanwhile.
                if s.runs.iter().find(|r| r.id == id).is_some_and(|r| matches!(r.status, RunStatus::Completed | RunStatus::Failed)) {
                    continue;
                }
                Self::update(&mut s, id, |r| {
                    r.status = RunStatus::Stopped;
                    r.status_detail = Some("interrupted".into());
                    r.turn_started_at = None;
                    r.restart.stopped_by_quit = true;
                    r.restart.interrupted_while_waiting = waiting;
                });
            }
            for r in s.runs.iter_mut().filter(|r| r.status.is_active()) {
                r.status = RunStatus::Stopped;
                r.status_detail = Some("interrupted".into());
                r.turn_started_at = None;
            }
            s.dirty_runs = true;
            let ids: Vec<Uuid> = s.events.keys().copied().collect();
            s.dirty_events.extend(ids);
        }
        self.flush();
    }
}

/// De vragen van AskUserQuestion als vragen die Nook kan tonen.
fn question_items(input: &Value) -> Option<Vec<QuestionItem>> {
    let raw = input.get("questions")?.as_array()?;
    let items: Vec<QuestionItem> = raw
        .iter()
        .filter_map(|q| {
            let question = q.get("question")?.as_str()?.to_string();
            let options = q
                .get("options")
                .and_then(Value::as_array)
                .map(|o| {
                    o.iter()
                        .filter_map(|o| {
                            Some(QuestionOption {
                                label: o.get("label")?.as_str()?.into(),
                                description: o.get("description").and_then(Value::as_str).unwrap_or("").into(),
                                preview: crate::agents::models::read_preview(o),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            Some(QuestionItem {
                question,
                header: q.get("header").and_then(Value::as_str).unwrap_or("").chars().take(16).collect(),
                options,
                multi_select: q.get("multiSelect").and_then(Value::as_bool).unwrap_or(false),
            })
        })
        .collect();
    (!items.is_empty()).then_some(items)
}

/// "12 s · 845k tokens · $0,04"
pub fn result_line(usage: &TurnUsage, denials: usize) -> String {
    let mut parts = vec![];
    if let Some(s) = usage.duration_seconds {
        parts.push(duration(s));
    }
    let tokens = usage.input_tokens.unwrap_or(0)
        + usage.output_tokens.unwrap_or(0)
        + usage.cache_read_tokens.unwrap_or(0)
        + usage.cache_write_tokens.unwrap_or(0);
    if tokens > 0 {
        parts.push(format!("{} tokens", crate::agents::history::format_tokens(tokens)));
    }
    if let Some(c) = usage.reported_cost_usd {
        parts.push(cost(c));
    }
    if denials > 0 {
        parts.push(format!("{denials} geweigerd"));
    }
    parts.join(" · ")
}

pub fn duration(seconds: f64) -> String {
    let total = seconds.round() as i64;
    if total < 60 {
        return format!("{total}s");
    }
    let minutes = total / 60;
    if minutes < 60 {
        return format!("{minutes}m {}s", total % 60);
    }
    format!("{}u {}m", minutes / 60, minutes % 60)
}

pub fn cost(usd: f64) -> String {
    if usd > 0.0 && usd < 0.01 {
        "< $0,01".into()
    } else {
        format!("${usd:.2}").replace('.', ",")
    }
}

/// De laatste regels van de foutuitvoer, zonder ANSI-codes. Herkent "niet ingelogd" en een verouderde agent.
pub fn clean_error(raw: &str, status: i32) -> String {
    let ansi = regex::Regex::new("\u{1b}\\[[0-9;]*[A-Za-z]").unwrap();
    let stripped = ansi.replace_all(raw, "");
    let lines: Vec<&str> = stripped.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    let tail = lines[lines.len().saturating_sub(6)..].join("\n");
    let lower = tail.to_lowercase();
    if lower.contains("not logged in") || lower.contains("please run /login") || lower.contains("authenticat") {
        return tr(
            "Dit account is niet ingelogd. Log in via Instellingen › Agents › Accounts en probeer opnieuw.",
            "This account is not signed in. Sign in under Settings › Agents › Accounts and try again.",
        )
        .into();
    }
    if lower.contains("unknown option") || lower.contains("unexpected argument") {
        let short: String = tail.chars().take(400).collect();
        return trf(
            "Je versie van de agent kent een van de opties niet. Werk hem bij en probeer opnieuw.\n{short}",
            "Your version of the agent does not know one of the options. Update it and try again.\n{short}",
            &[("short", &short)],
        );
    }
    if tail.is_empty() {
        return trf(
            "De agent stopte onverwacht (code {status}).",
            "The agent stopped unexpectedly (code {status}).",
            &[("status", &status)],
        );
    }
    tail.chars().take(800).collect()
}

/// Vraagt een proces netjes te stoppen (Ctrl-C).
fn interrupt(pid: Option<u32>) {
    #[cfg(unix)]
    if let Some(pid) = pid.filter(|p| *p > 1) {
        // SAFETY: een signaal naar een proces dat Nook zelf startte.
        unsafe {
            libc::kill(pid as i32, libc::SIGINT);
        }
    }
    #[cfg(not(unix))]
    let _ = pid;
}

fn terminate(pid: Option<u32>) {
    #[cfg(unix)]
    if let Some(pid) = pid.filter(|p| *p > 1) {
        // SAFETY: een signaal naar een proces dat Nook zelf startte.
        unsafe {
            libc::kill(pid as i32, libc::SIGTERM);
        }
    }
    #[cfg(not(unix))]
    let _ = pid;
}

/// Een sessie als rij in de lijst Agents, voor het kaartje "klaar" in de balk.
pub fn attention_summary(text: &str) -> String {
    crate::agents::text::one_line(text, 220)
}

impl Manager {
    /// A new session that starts from this one (`fork` on the Mac). Claude Code copies its own conversation
    /// (`--fork-session` on its first turn); any other agent, and a fork from an earlier point (`keep`: the number of
    /// timeline entries that stay), starts from a summary of what happened. It works in the same folder and never owns
    /// a worktree, so removing it cannot take the original's. Not while the original works.
    pub fn fork(&self, id: Uuid, keep: Option<usize>) -> Result<Uuid, String> {
        let mut out = Out::default();
        let new_id = Uuid::new_v4();
        {
            let mut s = self.lock();
            Self::load_timeline(&self.store, &mut s, id);
            let source = s
                .runs
                .iter()
                .find(|r| r.id == id)
                .cloned()
                .ok_or(tr("Deze sessie bestaat niet meer.", "This session no longer exists."))?;
            if source.status.is_active() || s.has_active_driver(id) {
                return Err(tr(
                    "Dat kan niet terwijl de agent werkt. Wacht tot de beurt klaar is of stop hem.",
                    "Not while the agent works. Wait for the turn to finish, or stop it.",
                )
                .into());
            }
            let all = s.events.get(&id).cloned().unwrap_or_default();
            let partial = keep.is_some_and(|k| k < all.len());
            let events: Vec<RunEvent> = all.into_iter().take(keep.unwrap_or(usize::MAX)).collect();
            // The agent's own fork copies the whole conversation, so a fork from an earlier point always gets a summary.
            let native = source.provider.capabilities().native_fork && !partial && source.provider_session_id.is_some();
            let now = Utc::now();
            let mut copy = source.clone();
            copy.id = new_id;
            copy.title = trf("Vork van {title}", "Fork of {title}", &[("title", &source.title)]);
            copy.status = RunStatus::Completed;
            copy.status_detail = None;
            copy.created_at = now;
            copy.updated_at = now;
            copy.archived = false;
            copy.usage = RunUsage::default();
            copy.turn_started_at = None;
            copy.reviewed_at = None;
            copy.checkpoints = vec![];
            copy.limited_at = None;
            copy.limit_reset_at = None;
            copy.auto_resume = false;
            copy.isolation = IsolationMode::Folder;
            copy.worktree_path = None;
            copy.base_branch = None;
            copy.pending_handoff = None;
            copy.conversation = None;
            copy.pending_rollback = None;
            copy.compacting = false;
            if !native {
                copy.goal = None;
                copy.provider_session_id = None;
                copy.extra_projects_told = None;
                copy.pending_handoff =
                    super::handoff::render(&events, 0, source.provider.display_name(), super::handoff::TOKEN_BUDGET).map(|h| h.text);
            }
            s.runs.insert(0, copy);
            s.events.insert(new_id, events);
            s.dirty_events.insert(new_id);
            s.dirty_runs = true;
            if native {
                s.fork_next.insert(new_id);
            }
            let text = if native {
                trf(
                    "Vork van \"{title}\": de agent gaat verder in een kopie van zijn eigen gesprek.",
                    "Fork of \"{title}\": the agent continues in a copy of its own conversation.",
                    &[("title", &source.title)],
                )
            } else {
                trf(
                    "Vork van \"{title}\": de agent start met een samenvatting van wat er gebeurde.",
                    "Fork of \"{title}\": the agent starts from a summary of what happened.",
                    &[("title", &source.title)],
                )
            };
            Self::append(&mut s, new_id, RunEvent::new(EventKind::System, text), &mut out);
        }
        out.push(ManagerEvent::Changed);
        self.emit(out);
        Ok(new_id)
    }
}

/// A short-lived Claude Code stream-json child process used for MCP connector sign-in and status polling while no turn
/// is running. Kept alive across the polling loop so OAuth flows with `callbackExpected: true` keep their local callback
/// listener running, and terminated immediately via `kill_on_drop(true)` when dropped.
struct IdleClaudeControl {
    _child: tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    stdout: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
}

impl IdleClaudeControl {
    fn spawn(input: &CommandInput) -> Result<Self, String> {
        let spec = command::spec(input);
        let base: BTreeMap<String, String> = std::env::vars().collect();
        let env = command::environment(&base, &spec.executable, &spec.extra_environment);
        let mut cmd = tokio::process::Command::new(&spec.executable);
        cmd.args(&spec.arguments)
            .current_dir(&spec.working_directory)
            .env_clear()
            .envs(&env)
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .stdin(std::process::Stdio::piped())
            .kill_on_drop(true);
        #[cfg(windows)]
        {
            cmd.creation_flags(0x0800_0000);
        }
        let mut child = cmd.spawn().map_err(|e| e.to_string())?;
        let stdin = child.stdin.take().ok_or_else(|| "missing stdin".to_string())?;
        let stdout = child.stdout.take().ok_or_else(|| "missing stdout".to_string())?;
        Ok(Self { _child: child, stdin, stdout: BufReader::new(stdout).lines() })
    }

    async fn request(&mut self, request_id: &str, line: &str, timeout: Duration) -> Result<(Option<Value>, Option<String>), String> {
        self.stdin.write_all(line.as_bytes()).await.map_err(|e| e.to_string())?;
        self.stdin.flush().await.map_err(|e| e.to_string())?;
        let target = request_id.to_string();
        let fut = async {
            while let Ok(Some(raw)) = self.stdout.next_line().await {
                for event in parsers::parse_claude(&raw) {
                    if let ClaudeEvent::ControlReply { request_id, response, error } = event {
                        if request_id == target {
                            return Ok((response, error));
                        }
                    }
                }
            }
            Err(tr("de agent draait niet", "the agent is not running").to_string())
        };
        tokio::time::timeout(timeout, fut)
            .await
            .map_err(|_| tr("de agent gaf geen inlogpagina", "the agent gave no sign-in page").to_string())?
    }
}

/// A short-lived `codex app-server` child process used for MCP connector sign-in and status polling while no turn is
/// running, terminated via `kill_on_drop(true)` when dropped.
struct IdleCodexControl {
    _child: tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    stdout: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    next_id: i64,
    thread_id: Option<String>,
}

impl IdleCodexControl {
    async fn spawn(input: &CommandInput) -> Result<Self, String> {
        let mut extra = input.account_environment.clone();
        extra.insert("NOOK_RUN_ID".into(), input.run_id.clone());
        let base: BTreeMap<String, String> = std::env::vars().collect();
        let env = command::environment(&base, &input.executable, &extra);
        let mut cmd = tokio::process::Command::new(&input.executable);
        cmd.arg("app-server")
            .current_dir(&input.working_directory)
            .env_clear()
            .envs(&env)
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .stdin(std::process::Stdio::piped())
            .kill_on_drop(true);
        #[cfg(windows)]
        {
            cmd.creation_flags(0x0800_0000);
        }
        let mut child = cmd.spawn().map_err(|e| e.to_string())?;
        let stdin = child.stdin.take().ok_or_else(|| "missing stdin".to_string())?;
        let stdout = child.stdout.take().ok_or_else(|| "missing stdout".to_string())?;
        let mut this = Self { _child: child, stdin, stdout: BufReader::new(stdout).lines(), next_id: 1, thread_id: None };
        let (_, init_err) = this
            .request(
                "initialize",
                serde_json::json!({
                    "clientInfo": {"name": "nook", "title": "Nook", "version": env!("CARGO_PKG_VERSION")},
                    "capabilities": {"experimentalApi": true}
                }),
                Duration::from_secs(15),
            )
            .await?;
        if let Some(err) = init_err {
            return Err(err);
        }
        let notif = format!("{}\n", serde_json::json!({"method": "initialized", "params": {}}));
        this.stdin.write_all(notif.as_bytes()).await.map_err(|e| e.to_string())?;
        this.stdin.flush().await.map_err(|e| e.to_string())?;

        let mut params = serde_json::json!({"cwd": input.working_directory});
        let method = if let Some(resume) = input.resume_session_id.as_ref().filter(|s| !s.is_empty()) {
            params["threadId"] = serde_json::json!(resume);
            params["excludeTurns"] = serde_json::json!(true);
            "thread/resume"
        } else {
            "thread/start"
        };
        let (thread_res, _) = this.request(method, params, Duration::from_secs(15)).await?;
        this.thread_id = thread_res
            .as_ref()
            .and_then(|v| v.pointer("/thread/id"))
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| input.resume_session_id.clone());
        Ok(this)
    }

    async fn request(&mut self, method: &str, params: Value, timeout: Duration) -> Result<(Option<Value>, Option<String>), String> {
        let id = self.next_id;
        self.next_id += 1;
        let line = format!("{}\n", serde_json::json!({"id": id, "method": method, "params": params}));
        self.stdin.write_all(line.as_bytes()).await.map_err(|e| e.to_string())?;
        self.stdin.flush().await.map_err(|e| e.to_string())?;
        let fut = async {
            while let Ok(Some(raw)) = self.stdout.next_line().await {
                if let Some(driver::Message::Response { id: reply_id, result, error }) = driver::parse(&raw) {
                    if reply_id == id {
                        let resp = error.is_none().then_some(result);
                        return Ok((resp, error));
                    }
                }
            }
            Err(tr("de agent draait niet", "the agent is not running").to_string())
        };
        tokio::time::timeout(timeout, fut)
            .await
            .map_err(|_| tr("de agent gaf geen inlogpagina", "the agent gave no sign-in page").to_string())?
    }
}

impl Manager {
    /// Voor tests: wacht tot de sessie niet meer loopt.
    pub async fn wait_idle(&self, id: Uuid, limit: Duration) -> bool {
        let start = std::time::Instant::now();
        while start.elapsed() < limit {
            let idle = {
                let s = self.lock();
                !s.has_active_driver(id) && s.runs.iter().find(|r| r.id == id).is_some_and(|r| !r.status.is_active())
            };
            if idle {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        false
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn fake_claude(dir: &Path) -> String {
        let path = dir.join("claude");
        std::fs::write(
            &path,
            r#"#!/bin/sh
read first
echo '{"type":"system","subtype":"init","session_id":"fake-1","model":"fake-model"}'
echo '{"type":"stream_event","parent_tool_use_id":null,"event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Ik "}}}'
echo '{"type":"assistant","parent_tool_use_id":null,"message":{"id":"m1","content":[{"type":"text","text":"Ik kijk even."},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"rm -rf build"}}],"usage":{"input_tokens":3,"output_tokens":4}}}'
printf '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build"}}}\n'
read answer
echo "$answer" | grep -q '"behavior":"allow"' || exit 3
echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"weg","is_error":false}]}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Klaar.","session_id":"fake-1","total_cost_usd":0.01,"usage":{"input_tokens":3,"output_tokens":4}}'
read rest
"#,
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path.to_string_lossy().into_owned()
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn claude_turn_with_approval_and_resume_after_restart() {
        let root = std::env::temp_dir().join(format!("nook-manager-{}", Uuid::new_v4()));
        let project = root.join("project");
        std::fs::create_dir_all(&project).unwrap();
        let exe = fake_claude(&root);
        let events = Arc::new(Mutex::new(Vec::<String>::new()));
        let log = events.clone();
        let hooks = || Hooks {
            executable: Box::new({
                let exe = exe.clone();
                move |_| Some(exe.clone())
            }),
            account_environment: Box::new(|_| BTreeMap::new()),
            bridge: Box::new(|| None),
            worktree_root: Box::new(|| "/tmp".into()),
            auto_resume_limited: Box::new(|| false),
        };
        let manager = Manager::new(root.join("store"), hooks(), tokio::runtime::Handle::current(), move |e| {
            let name = match e {
                ManagerEvent::Approval(a) => format!("approval:{}", a.command),
                ManagerEvent::TurnFinished(r, last) => format!("finished:{:?}:{last}", r.status),
                _ => return,
            };
            log.lock().unwrap().push(name);
        });
        let recap = Arc::new(Mutex::new(crate::services::recap::RecapStore::default()));
        manager.recap.set(recap.clone());
        let config = NewRunConfig { task: "Ruim op".into(), project_path: project.to_string_lossy().into(), ..Default::default() };
        let id = manager.start(config, false).unwrap();
        let mut asked = false;
        for _ in 0..200 {
            if !manager.pending_approvals().is_empty() {
                asked = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(asked, "toestemming gevraagd");
        let approval = manager.pending_approvals()[0].clone();
        assert!(approval.danger, "rm -rf is riskant");
        assert_eq!(manager.run(id).unwrap().status, RunStatus::WaitingApproval);
        // Zo ziet de telefoon het: een goedkeuring die alleen op de computer kan.
        let phone =
            crate::companion::sessions::run_session(&manager.run(id).unwrap(), &manager.permissions(id), &manager.questions(id), "");
        assert_eq!(phone.digest.attention, "approval");
        assert_eq!((phone.digest.items[0].id.as_str(), phone.digest.items[0].detail.as_str()), ("r1", "Bash"));
        assert!(!phone.digest.items[0].can_allow);
        manager.decide(id, "r1", ApprovalDecision::Allow).unwrap();
        assert!(manager.wait_idle(id, Duration::from_secs(10)).await);
        let run = manager.run(id).unwrap();
        assert_eq!(run.status, RunStatus::Completed);
        assert_eq!(run.provider_session_id.as_deref(), Some("fake-1"));
        assert_eq!(run.resolved_model.as_deref(), Some("fake-model"));
        assert!((run.usage.reported_cost_usd.unwrap() - 0.01).abs() < 1e-9);
        let timeline = manager.timeline(id);
        assert!(timeline.iter().any(|e| e.kind == EventKind::Assistant && e.text == "Ik kijk even."));
        assert!(timeline
            .iter()
            .any(|e| e.kind == EventKind::Tool && e.state == Some(EventState::Done) && e.output.as_deref() == Some("weg")));
        assert!(timeline.iter().any(|e| e.kind == EventKind::Approval && e.state == Some(EventState::Allowed)));
        assert!(events.lock().unwrap().iter().any(|e| e.starts_with("finished:Completed:Ik kijk even.")));
        assert_eq!(manager.last_answer(id), "Ik kijk even.");
        let week = recap.lock().unwrap().summary(chrono::Local::now().date_naive());
        assert_eq!((week.sessions, week.prompts, week.commands, week.allowed), (1, 1, 1, 1));
        assert_eq!(week.top_project.as_deref(), Some("project"));
        manager.flush();

        // Na een herstart staat alles er nog.
        let again = Manager::new(root.join("store"), hooks(), tokio::runtime::Handle::current(), |_| {});
        let restored = again.run(id).unwrap();
        assert_eq!(restored.provider_session_id.as_deref(), Some("fake-1"));
        assert!(again.timeline(id).iter().any(|e| e.text == "Ik kijk even."));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn helpers() {
        assert_eq!(duration(42.0), "42s");
        assert_eq!(duration(125.0), "2m 5s");
        assert_eq!(cost(0.004), "< $0,01");
        assert_eq!(cost(1.5), "$1,50");
        assert!(clean_error("\u{1b}[31mError: not logged in\u{1b}[0m", 1).contains("not signed in"));
        assert_eq!(clean_error("", 2), "The agent stopped unexpectedly (code 2).");
        assert_eq!(
            result_line(&TurnUsage { duration_seconds: Some(3.0), input_tokens: Some(1200), ..Default::default() }, 1),
            "3s · 1,2k tokens · 1 geweigerd"
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn goal_commands_compaction_and_context_usage() {
        let root = std::env::temp_dir().join(format!("nook-manager-goal-{}", Uuid::new_v4()));
        let project = root.join("project");
        std::fs::create_dir_all(&project).unwrap();
        let hooks = || Hooks {
            executable: Box::new(|_| Some("/usr/bin/true".into())),
            account_environment: Box::new(|_| BTreeMap::new()),
            bridge: Box::new(|| None),
            worktree_root: Box::new(|| "/tmp".into()),
            auto_resume_limited: Box::new(|| false),
        };
        let manager = Manager::new(root.join("store"), hooks(), tokio::runtime::Handle::current(), |_| {});
        let id = manager
            .adopt(
                RunProvider::Claude,
                "sess-1",
                "claude",
                project.to_str().unwrap(),
                "Goal test",
                vec![(EventKind::User, "Hello world".into()), (EventKind::Assistant, "Hi there!".into())],
                false,
            )
            .unwrap();

        // `/goal <text>` sets and persists the goal.
        manager.send(id, "/goal Ship AG-67 parity").unwrap();
        assert_eq!(manager.run(id).unwrap().goal.as_deref(), Some("Ship AG-67 parity"));
        assert!(manager.timeline(id).iter().any(|e| e.kind == EventKind::System && e.tool.as_deref() == Some("goal")));

        // Inline edit via `set_goal` updates without requiring a turn.
        assert_eq!(manager.set_goal(id, Some("  Polish UX  ".into())).unwrap().as_deref(), Some("Polish UX"));
        assert_eq!(manager.run(id).unwrap().goal.as_deref(), Some("Polish UX"));
        manager.flush();

        // Reload preserves the goal.
        let reloaded = Manager::new(root.join("store"), hooks(), tokio::runtime::Handle::current(), |_| {});
        assert_eq!(reloaded.run(id).unwrap().goal.as_deref(), Some("Polish UX"));

        // `/goal clear` and bare `/goal` clear the goal.
        reloaded.send(id, "/goal clear").unwrap();
        assert_eq!(reloaded.run(id).unwrap().goal, None);
        reloaded.send(id, "/goal Temporary").unwrap();
        assert_eq!(reloaded.run(id).unwrap().goal.as_deref(), Some("Temporary"));
        reloaded.send(id, "/goal").unwrap();
        assert_eq!(reloaded.run(id).unwrap().goal, None);

        // Context breakdown & compaction lifecycle.
        {
            let mut s = reloaded.lock();
            Manager::update(&mut s, id, |r| {
                r.usage.context_window = Some(200_000);
                r.usage.context_tokens = Some(135_000);
            });
        }
        let usage = reloaded.context_usage(id).expect("expected context usage");
        assert_eq!(usage.level, super::super::context_usage::ContextLevel::Warning);
        assert_eq!(usage.auto_compact_at, Some(160_000));
        assert!(!usage.compacting);

        {
            let mut s = reloaded.lock();
            let mut out = Out::default();
            Manager::compaction_started(&mut s, id, &mut out);
        }
        assert!(reloaded.run(id).unwrap().compacting);
        assert!(reloaded.context_usage(id).unwrap().compacting);

        {
            let mut s = reloaded.lock();
            let mut out = Out::default();
            Manager::compaction_finished(&mut s, id, &mut out);
        }
        assert!(!reloaded.run(id).unwrap().compacting);
        assert!(reloaded.run(id).unwrap().usage.context_tokens.is_none());

        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn capacity_queues_cancels_and_promotes_waiting_turns() {
        struct ResetCap;
        impl Drop for ResetCap {
            fn drop(&mut self) {
                super::super::capacity::set_max_working_sessions(0);
            }
        }
        let _reset = ResetCap;

        let root = std::env::temp_dir().join(format!("nook-cap-{}", Uuid::new_v4()));
        let project = root.join("project");
        std::fs::create_dir_all(&project).unwrap();
        let hooks = Hooks {
            executable: Box::new(|_| Some("/usr/bin/true".into())),
            account_environment: Box::new(|_| BTreeMap::new()),
            bridge: Box::new(|| None),
            worktree_root: Box::new(|| "/tmp".into()),
            auto_resume_limited: Box::new(|| false),
        };
        let manager = Manager::new(root.join("store"), hooks, tokio::runtime::Handle::current(), |_| {});
        let a = manager.adopt(RunProvider::Claude, "s-a", "claude", project.to_str().unwrap(), "Run A", vec![], false).unwrap();
        let b = manager.adopt(RunProvider::Claude, "s-b", "claude", project.to_str().unwrap(), "Run B", vec![], false).unwrap();
        let c = manager.adopt(RunProvider::Claude, "s-c", "claude", project.to_str().unwrap(), "Run C", vec![], false).unwrap();

        // Telemetry provider hook works and overrides default.
        assert!(!manager.has_telemetry_provider());
        manager.set_telemetry_provider(|| {
            let mut endpoints = BTreeMap::new();
            endpoints.insert(crate::services::telemetry::OtlpSignal::Traces, "http://localhost:4318/v1/traces".into());
            crate::services::telemetry::OtlpConfig { enabled: true, endpoints, ..Default::default() }
        });
        assert!(manager.has_telemetry_provider());
        assert!(manager.resolve_telemetry().is_exporting());

        // Cap at 1 working session and mark A as actively running.
        super::super::capacity::set_max_working_sessions(1);
        {
            let mut s = manager.lock();
            Manager::update(&mut s, a, |r| {
                r.move_to(RunStatus::Running, None, Utc::now());
            });
        }

        // B and C wait in FIFO order without spawning.
        assert!(manager.wait_for_capacity(b, "prompt b", "/usr/bin/true", true));
        assert!(manager.wait_for_capacity(c, "prompt c", "/usr/bin/true", true));
        assert!(manager.is_waiting_for_capacity(b));
        assert!(manager.is_waiting_for_capacity(c));
        assert_eq!(manager.run(b).unwrap().status, RunStatus::Preparing);
        assert!(manager.run(b).unwrap().status_detail.is_some());
        assert!(manager.timeline(b).iter().any(|e| e.kind == EventKind::User && e.text == "prompt b"));

        // Stopping a waiting turn cancels it cleanly without freeing A's slot.
        manager.stop(b);
        assert!(!manager.is_waiting_for_capacity(b));
        assert_eq!(manager.run(b).unwrap().status, RunStatus::Stopped);
        assert!(manager.is_waiting_for_capacity(c));

        // Stopping A (no backing process) frees the slot and auto-promotes C out of the waiting queue.
        manager.stop(a);
        assert_eq!(manager.run(a).unwrap().status, RunStatus::Stopped);
        assert!(!manager.is_waiting_for_capacity(c), "C should be dequeued and launched once A stops");

        manager.shutdown();
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn worktree_setup_progress_and_blocking_scripts() {
        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
        let root = std::env::temp_dir().join(format!("nook-wt-setup-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        let hooks = Hooks {
            executable: Box::new(|_| Some("/nonexistent-agent".into())),
            account_environment: Box::new(|_| BTreeMap::new()),
            bridge: Box::new(|| None),
            worktree_root: Box::new({
                let wt = root.join("wt");
                move || wt.to_string_lossy().into_owned()
            }),
            auto_resume_limited: Box::new(|| false),
        };
        let manager = Manager::new(root.join("store"), hooks, rt.handle().clone(), |_| {});

        // 1. Remote-base refresh cache throttles repeat fetches within 2 minutes.
        let t0 = Utc::now();
        assert!(manager.should_refresh_remote_base("/repo", "origin/main", t0));
        assert!(!manager.should_refresh_remote_base("/repo", "origin/main", t0 + chrono::Duration::seconds(60)));
        assert!(manager.should_refresh_remote_base("/repo", "origin/main", t0 + chrono::Duration::seconds(121)));
        assert!(manager.should_refresh_remote_base("/repo", "origin/dev", t0));

        // 2. Setup checklist visibility & clearing on first agent output or error.
        let id = Uuid::new_v4();
        let run = WorkspaceRun {
            id,
            title: "Setup test".into(),
            task: "Do work".into(),
            provider: RunProvider::Claude,
            profile_id: String::new(),
            model: String::new(),
            resolved_model: None,
            mode: ExecutionMode::Agent,
            permission: PermissionPolicy::Ask,
            isolation: IsolationMode::Worktree,
            project_path: root.to_string_lossy().into_owned(),
            working_directory: root.to_string_lossy().into_owned(),
            repo_root: None,
            branch: Some("nook/test".into()),
            base_branch: Some("main".into()),
            worktree_path: None,
            instructions: String::new(),
            status: RunStatus::Preparing,
            status_detail: None,
            provider_session_id: None,
            created_at: t0,
            updated_at: t0,
            archived: false,
            usage: RunUsage::default(),
            turn_started_at: Some(t0),
            reviewed_at: None,
            last_change_at: None,
            changed_files: None,
            lines_added: None,
            lines_removed: None,
            checkpoints: vec![],
            limited_at: None,
            limit_reset_at: None,
            auto_resume: false,
            effort: None,
            pending_handoff: None,
            conversation: None,
            pending_rollback: None,
            goal: None,
            compacting: false,
            tasks: None,
            restart: Default::default(),
            prompt_cache: None,
            extra_projects: vec![],
            extra_projects_told: None,
            other_projects: vec![],
            remote: None,
        };
        {
            let mut s = manager.lock();
            s.runs.push(run);
            s.events.insert(id, vec![]);
            let mut progress = WorktreeSetupProgress::new(t0);
            progress.begin(SetupStep::StartAgent, t0);
            s.worktree_setups.insert(id, progress);
        }
        assert!(manager.visible_setup(id).is_some());

        // User/system events keep the checklist alive; assistant output clears it.
        {
            let mut out = Out::default();
            let mut s = manager.lock();
            Manager::append(&mut s, id, RunEvent::new(EventKind::System, "still starting"), &mut out);
        }
        assert!(manager.visible_setup(id).is_some());
        {
            let mut out = Out::default();
            let mut s = manager.lock();
            Manager::append(&mut s, id, RunEvent::new(EventKind::Assistant, "Hello!"), &mut out);
        }
        assert!(manager.visible_setup(id).is_none());

        // 3. Blocking setup script reports failure when terminal closes without writing exit status.
        manager.set_script_runner(|_, _, _| Some(Box::new(|| false)));
        let blocking_script = ProjectScript {
            id: "setup".into(),
            name: "Install deps".into(),
            command: "pnpm install".into(),
            run_on_worktree_create: true,
            preview_url: None,
            auto_open_preview: false,
            stop_on_settle: false,
            run_on_settle: false,
            async_run: false,
        };
        let err = rt.block_on(manager.start_setup_scripts(id, &root.to_string_lossy(), &[blocking_script]));
        assert!(err.is_some(), "closing a blocking setup script terminal before exit code must fail setup");

        manager.shutdown();
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn approved_setup_scripts_gate_and_log_skipped() {
        let root = std::env::temp_dir().join(format!("nook-script-trust-mgr-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let hooks = Hooks {
            executable: Box::new(|_| Some("/nonexistent-agent".into())),
            account_environment: Box::new(|_| BTreeMap::new()),
            bridge: Box::new(|| None),
            worktree_root: Box::new({
                let wt = root.join("wt");
                move || wt.to_string_lossy().into_owned()
            }),
            auto_resume_limited: Box::new(|| false),
        };
        let manager = Manager::new(root.join("ws"), hooks, rt.handle().clone(), |_| {});
        let id = Uuid::new_v4();
        let t0 = Utc::now();
        {
            let mut s = manager.lock();
            s.runs.push(WorkspaceRun {
                id,
                title: "Test".into(),
                task: "Do work".into(),
                provider: RunProvider::Claude,
                profile_id: String::new(),
                model: String::new(),
                resolved_model: None,
                mode: ExecutionMode::Agent,
                permission: PermissionPolicy::AcceptEdits,
                isolation: IsolationMode::Worktree,
                project_path: root.to_string_lossy().into_owned(),
                working_directory: root.to_string_lossy().into_owned(),
                repo_root: None,
                branch: None,
                base_branch: None,
                worktree_path: None,
                instructions: String::new(),
                status: RunStatus::Preparing,
                status_detail: None,
                provider_session_id: None,
                created_at: t0,
                updated_at: t0,
                archived: false,
                usage: RunUsage::default(),
                turn_started_at: None,
                reviewed_at: None,
                last_change_at: None,
                changed_files: None,
                lines_added: None,
                lines_removed: None,
                checkpoints: Vec::new(),
                limited_at: None,
                limit_reset_at: None,
                auto_resume: false,
                effort: None,
                pending_handoff: None,
                conversation: None,
                pending_rollback: None,
                goal: None,
                compacting: false,
                tasks: None,
                restart: Default::default(),
                prompt_cache: None,
                extra_projects: Vec::new(),
                extra_projects_told: None,
                other_projects: Vec::new(),
                remote: None,
            });
            s.events.insert(id, Vec::new());
        }
        let project = root.to_string_lossy().into_owned();
        let scripts = vec![ProjectScript {
            id: "install".into(),
            name: "Install deps".into(),
            command: "npm ci".into(),
            run_on_worktree_create: true,
            preview_url: None,
            auto_open_preview: false,
            stop_on_settle: false,
            run_on_settle: false,
            async_run: true,
        }];

        // Skip: logs skipped event and returns empty list.
        let m1 = Arc::clone(&manager);
        let p1 = project.clone();
        let s1 = scripts.clone();
        let skipped_out = rt.block_on(async move {
            let task = tokio::spawn({
                let m = Arc::clone(&m1);
                async move { m.approved_setup_scripts(id, &p1, &p1, &s1).await }
            });
            for _ in 0..100 {
                if !m1.pending_script_approvals().is_empty() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            let req = m1.pending_script_approvals().pop().expect("request must be queued");
            assert_eq!(req.run_id, Some(id));
            assert!(m1.script_approvals().decide(req.id, super::project_script_trust::ScriptApprovalDecision::Skip));
            task.await.unwrap()
        });
        assert!(skipped_out.is_empty());
        assert!(manager.timeline(id).iter().any(|e| e.kind == EventKind::System && e.text.contains("Install deps")));

        // Always allow: remembers command and subsequent call runs immediately without asking.
        let m2 = Arc::clone(&manager);
        let p2 = project.clone();
        let s2 = scripts.clone();
        let always_out = rt.block_on(async move {
            let task = tokio::spawn({
                let m = Arc::clone(&m2);
                async move { m.approved_setup_scripts(id, &p2, &p2, &s2).await }
            });
            for _ in 0..100 {
                if !m2.pending_script_approvals().is_empty() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            let req = m2.pending_script_approvals().pop().expect("request must be queued");
            assert!(m2.script_approvals().decide(req.id, super::project_script_trust::ScriptApprovalDecision::Always));
            task.await.unwrap()
        });
        assert_eq!(always_out.len(), 1);
        let instant = rt.block_on(manager.approved_setup_scripts(id, &project, &project, &scripts));
        assert_eq!(instant.len(), 1);
        assert!(manager.pending_script_approvals().is_empty());

        manager.shutdown();
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn connector_sign_in_lifecycle_and_sharing() {
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("nook-connector-signin-{}", Uuid::new_v4()));
        let project = root.join("proj");
        std::fs::create_dir_all(&project).unwrap();
        let flag = root.join("connected.flag");
        let script = root.join("fake-claude-mcp");
        std::fs::write(
            &script,
            format!(
                r#"#!/bin/sh
FLAG="{flag}"
while IFS= read -r line; do
  case "$line" in
    *'"type":"user"'*)
      printf '{{"type":"system","subtype":"init","session_id":"s-mcp","model":"claude-sonnet-4-6","mcp_servers":[{{"name":"claude.ai Supabase","status":"needs-auth"}},{{"name":"nook","status":"connected"}}]}}\n'
      printf '{{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"s-mcp"}}\n'
      exit 0
      ;;
    *'"subtype":"mcp_authenticate"'*)
      req=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
      case "$line" in
        *'"serverName":"plugin:work:dropped"'*)
          printf '{{"type":"control_response","response":{{"subtype":"error","request_id":"%s","error":"Server not found"}}}}\n' "$req"
          ;;
        *)
          printf '{{"type":"control_response","response":{{"subtype":"success","request_id":"%s","response":{{"authUrl":"https://claude.ai/connect/supabase","callbackExpected":false}}}}}}\n' "$req"
          ;;
      esac
      ;;
    *'"subtype":"mcp_reconnect"'*)
      req=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
      touch "$FLAG"
      printf '{{"type":"control_response","response":{{"subtype":"success","request_id":"%s","response":{{}}}}}}\n' "$req"
      ;;
    *'"subtype":"mcp_status"'*)
      req=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
      if [ -f "$FLAG" ]; then
        printf '{{"type":"control_response","response":{{"subtype":"success","request_id":"%s","response":{{"mcpServers":[{{"name":"claude.ai Supabase","status":"connected"}}]}}}}}}\n' "$req"
      else
        printf '{{"type":"control_response","response":{{"subtype":"success","request_id":"%s","response":{{"mcpServers":[{{"name":"claude.ai Supabase","status":"needs-auth"}}]}}}}}}\n' "$req"
      fi
      ;;
  esac
done
"#,
                flag = flag.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();

        let rt = tokio::runtime::Runtime::new().unwrap();
        let exec = script.to_string_lossy().into_owned();
        let manager = Manager::new(
            root.join("store"),
            Hooks {
                executable: Box::new(move |_| Some(exec.clone())),
                account_environment: Box::new(|_| BTreeMap::new()),
                bridge: Box::new(|| None),
                worktree_root: Box::new(String::new),
                auto_resume_limited: Box::new(|| false),
            },
            rt.handle().clone(),
            |_| {},
        );

        let cfg = NewRunConfig { task: "hi".into(), project_path: project.to_string_lossy().into(), ..Default::default() };
        let id = manager.start(cfg.clone(), false).unwrap();
        assert!(rt.block_on(manager.wait_idle(id, Duration::from_secs(5))));

        // System/init reported claude.ai Supabase as needs-auth.
        let list = manager.connector_sign_ins_for(id);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].name, "claude.ai Supabase");
        assert_eq!(list[0].title, "Supabase");
        assert_eq!(list[0].icon_domain.as_deref(), Some("supabase.com"));
        assert!(!list[0].waiting);

        // Create a sibling session on the same agent/account that also lists Supabase.
        let cfg2 = NewRunConfig { task: "hi2".into(), project_path: project.to_string_lossy().into(), ..Default::default() };
        let sibling = manager.start(cfg2, false).unwrap();
        assert!(rt.block_on(manager.wait_idle(sibling, Duration::from_secs(5))));
        manager.note_connectors_needing_sign_in(sibling, vec!["claude.ai Supabase".into(), "claude.ai Figma".into()]);
        assert_eq!(manager.connector_sign_ins_for(sibling).len(), 2);

        // Sign in on the first session: opens authUrl, polls mcp_reconnect + mcp_status, clears both sessions!
        let opened: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(vec![]));
        let opened_cb = opened.clone();
        rt.block_on(manager.sign_in_connector_with_timing(
            id,
            "claude.ai Supabase".into(),
            Arc::new(move |u| opened_cb.lock().unwrap().push(u.to_string())),
            Duration::from_secs(5),
            Duration::from_millis(50),
        ));
        assert_eq!(opened.lock().unwrap().as_slice(), &["https://claude.ai/connect/supabase"]);

        // Wait briefly for the polling task to complete and mark Supabase connected.
        rt.block_on(async {
            for _ in 0..40 {
                if manager.connector_sign_ins_for(id).is_empty() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        });
        assert!(manager.connector_sign_ins_for(id).is_empty());
        // Sibling session automatically dropped Supabase too while keeping Figma.
        let sibling_left = manager.connector_sign_ins_for(sibling);
        assert_eq!(sibling_left.len(), 1);
        assert_eq!(sibling_left[0].name, "claude.ai Figma");
        // Connected notice was added to the timeline.
        let timeline = manager.timeline(id);
        assert!(timeline.iter().any(|e| e.kind == EventKind::System && e.text.contains("Supabase")));

        // Hiding a connector clears waiting state.
        manager.note_connectors_needing_sign_in(sibling, vec!["claude.ai Figma".into()]);
        manager.set_connector_waiting(sibling, "claude.ai Figma", true);
        assert!(manager.connector_sign_ins_for(sibling)[0].waiting);
        manager.hide_connector_sign_ins(sibling, &["claude.ai Figma".into()]);
        assert!(!manager.connector_sign_ins_for(sibling)[0].waiting);

        // Recheck after auth error when connector disappeared logs a System "no longer needed" note instead of Error.
        manager.note_connectors_needing_sign_in(id, vec!["plugin:work:dropped".into()]);
        rt.block_on(manager.sign_in_connector_with_timing(
            id,
            "plugin:work:dropped".into(),
            Arc::new(|_| {}),
            Duration::from_secs(1),
            Duration::from_millis(50),
        ));
        let timeline_after = manager.timeline(id);
        assert!(timeline_after.iter().any(|e| e.kind == EventKind::System && e.text.contains("dropped")));

        manager.shutdown();
        let _ = std::fs::remove_dir_all(root);
    }
}

#[cfg(test)]
mod search_tests {
    use super::snippet;

    #[test]
    fn cuts_the_words_around_a_match() {
        assert_eq!(snippet("Fix the login bug", "login").as_deref(), Some("Fix the login bug"));
        let long = format!("{}needle{}", "a ".repeat(40), " b".repeat(40));
        let s = snippet(&long, "needle").unwrap();
        assert!(s.starts_with('…') && s.ends_with('…') && s.contains("needle"));
        assert_eq!(snippet("nothing here", "needle"), None);
    }
}
