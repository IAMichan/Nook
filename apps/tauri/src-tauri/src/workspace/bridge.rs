//! De werkruimte-brug (`WorkspaceBridge` op de Mac): Nooks terminal, browser en pull requests voor coding-agents. Agents
//! komen binnen via `nook-mcp`, dat elk MCP-bericht over de lokale verbinding `bridge` doorgeeft.
//!
//! Nook is de poortwachter: lezen gebeurt meteen; een commando alleen meteen als het duidelijk onschuldig is (of de
//! sessie alle rechten heeft), gevaarlijke commando's worden geweigerd, en een pull request wacht altijd op jou. In
//! Plan-modus mag een agent alleen kijken. Alles wat een agent hier doet is zichtbaar en komt in het auditlog.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine;
use chrono::{DateTime, Utc};
use nook_core::agents::ipc::{self, BoxStream};
use nook_core::agents::models::{AgentApproval, ApprovalOrigin};
use nook_core::agents::risk::{self, RiskLevel};
use nook_core::i18n::{tr, trf};
use nook_core::workspace::bridge::{
    allowed_url, call_response, handle_rpc_for, page_verdict, verdict, BridgeCaller, BridgeTool, Reason, RpcAction, ToolResult, Verdict,
};
use nook_core::workspace::browser_script;
use nook_core::workspace::models::{EventKind, PermissionPolicy, WorkspaceRun};
use nook_core::workspace::paths::{self, Verdict as PathVerdict};
use nook_core::workspace::remote_bridge;
use nook_core::workspace::source_control::{RemoteRepository, SourceControlHost};
use serde_json::{Map, Value};
use tauri::{AppHandle, Emitter, Manager};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use uuid::Uuid;

pub mod cards;
mod nook;
mod pr_actions;
mod pulls;
mod schedule;
mod secrets;
mod sessions;
pub mod tasks;

use super::terminals::{TerminalInfo, TerminalOwner};
use super::WorkspaceState;
use crate::agents::{lock, AgentsState};
use crate::state::AppState;

/// Een verzoek van een agent dat in de balk op jouw beslissing wacht: een commando dat niet duidelijk onschuldig is,
/// of een pull request.
#[derive(Debug, Clone)]
pub struct BridgeRequest {
    pub id: String,
    pub caller: BridgeCaller,
    pub tool: BridgeTool,
    pub title: String,
    /// Alles wat er gaat gebeuren, nooit ingekort: wat je toestaat is wat je zag.
    pub detail: String,
    pub note: String,
    pub created: DateTime<Utc>,
    /// De verbinding van de agent; gaat die dicht (de agent stopte), dan wordt het verzoek ingetrokken.
    pub connection: String,
}

/// Resolution of a pending bridge approval card: allowed/denied, plus an optional secret typed by the user
/// (`(value, remember_in_nook)`) for `request_secret`.
#[derive(Debug, Clone, Default)]
pub(super) struct BridgeDecision {
    pub allowed: bool,
    pub secret: Option<(String, bool)>,
}

#[derive(Default)]
pub struct Bridge {
    pending: Mutex<Vec<BridgeRequest>>,
    waiters: Mutex<HashMap<String, tokio::sync::oneshot::Sender<BridgeDecision>>>,
}

/// Hoe lang een verzoek op jou wacht voordat de agent "niet toegestaan" hoort.
const APPROVAL_TIMEOUT: Duration = Duration::from_secs(600);

struct Context {
    agent_id: String,
    cwd: String,
    env: Map<String, Value>,
    connection: String,
    /// True when the request arrived on the loopback TCP listener forwarded from another machine via SSH.
    remote: bool,
}

impl Bridge {
    pub fn pending(&self) -> Vec<BridgeRequest> {
        lock(&self.pending).clone()
    }

    pub fn approval(r: &BridgeRequest) -> AgentApproval {
        AgentApproval {
            id: format!("bridge-{}", r.id),
            origin: ApprovalOrigin::Bridge { request_id: r.id.clone() },
            agent_name: r.caller.agent.clone(),
            project: nook_core::agents::text::project_name(&r.caller.directory),
            tool: r.tool.name().into(),
            title: r.title.clone(),
            command: r.detail.clone(),
            diff: vec![],
            note: r.note.clone(),
            danger: false,
            can_always: false,
            can_terminal: false,
            session_key: r.caller.run.as_ref().map(|id| format!("run:{id}")).unwrap_or_else(|| "bridge".into()),
            created: r.created,
            always_scope: None,
        }
    }

    pub fn decide(&self, app: &AppHandle, id: &str, allow: bool) -> bool {
        self.finish(app, id, BridgeDecision { allowed: allow, secret: None }, if allow { "Toegestaan" } else { "Geweigerd" })
    }

    /// Resolves a pending `request_secret` approval card with the value the user typed in the masked input.
    /// The secret value is passed directly to the waiting handler and never emitted or logged.
    pub fn submit_secret(&self, app: &AppHandle, id: &str, value: String, remember: bool) -> bool {
        let req_id = id.strip_prefix("bridge-").unwrap_or(id);
        self.finish(app, req_id, BridgeDecision { allowed: true, secret: Some((value, remember)) }, "Toegestaan")
    }

    fn finish(&self, app: &AppHandle, id: &str, decision: BridgeDecision, message: &str) -> bool {
        let Some(waiter) = lock(&self.waiters).remove(id) else { return false };
        lock(&self.pending).retain(|r| r.id != id);
        crate::agents::approval_gone(app, &format!("bridge-{id}"));
        let _ = app.emit("agent-approval-gone", serde_json::json!({"id": format!("bridge-{id}"), "message": message}));
        let _ = waiter.send(decision);
        true
    }

    async fn ask(
        &self,
        app: &AppHandle,
        caller: &BridgeCaller,
        tool: BridgeTool,
        title: String,
        detail: String,
        note: String,
        connection: &str,
    ) -> bool {
        self.ask_secret(app, caller, tool, title, detail, note, connection).await.allowed
    }

    async fn ask_secret(
        &self,
        app: &AppHandle,
        caller: &BridgeCaller,
        tool: BridgeTool,
        title: String,
        detail: String,
        note: String,
        connection: &str,
    ) -> BridgeDecision {
        let id = Uuid::new_v4().simple().to_string()[..8].to_string();
        let request = BridgeRequest {
            id: id.clone(),
            caller: caller.clone(),
            tool,
            title,
            detail,
            note,
            created: Utc::now(),
            connection: connection.into(),
        };
        let (tx, rx) = tokio::sync::oneshot::channel();
        lock(&self.waiters).insert(id.clone(), tx);
        lock(&self.pending).push(request.clone());
        let approval = Self::approval(&request);
        let _ = app.emit("agent-approval", &approval);
        crate::agents::present_approval(app, &approval);
        match tokio::time::timeout(APPROVAL_TIMEOUT, rx).await {
            Ok(Ok(decision)) => decision,
            _ => {
                self.finish(app, &id, BridgeDecision::default(), "Verlopen");
                BridgeDecision::default()
            }
        }
    }

    /// De agent hing op (gestopt, of zijn beurt is voorbij): zijn open verzoeken worden ingetrokken.
    fn connection_closed(&self, app: &AppHandle, connection: &str) {
        let ids: Vec<String> = lock(&self.pending).iter().filter(|r| r.connection == connection).map(|r| r.id.clone()).collect();
        for id in ids {
            self.finish(app, &id, BridgeDecision::default(), "Ingetrokken: de agent stopte");
        }
    }
}

/// Submits a masked secret entered by the user on a `request_secret` approval card (`ApprovalCard.svelte`).
#[tauri::command]
pub fn bridge_submit_secret(app: AppHandle, id: String, value: String, remember: bool) -> Result<(), String> {
    let trimmed = value.trim().to_string();
    if trimmed.is_empty() {
        return Err(tr("Vul eerst een waarde in.", "Enter a secret value first.").into());
    }
    let ws = workspace(&app).ok_or_else(|| tr("Deze vraag bestaat niet meer.", "This request no longer exists.").to_string())?;
    if ws.bridge.submit_secret(&app, &id, trimmed, remember) {
        Ok(())
    } else {
        Err(tr("Deze vraag bestaat niet meer.", "This request no longer exists.").into())
    }
}

/// Luistert op `bridge` (lokaal) en op een loopback-poort op `127.0.0.1` voor sessies op een andere machine (via ssh `-R`).
pub fn listen(app: &AppHandle) {
    let handle = app.clone();
    tauri::async_runtime::spawn(async move {
        let h = handle.clone();
        let on_connection: Arc<dyn Fn(BoxStream) + Send + Sync> = Arc::new(move |stream| {
            tauri::async_runtime::spawn(serve(h.clone(), stream, false));
        });
        if let Err(e) = ipc::listen(ipc::address("bridge"), on_connection).await {
            log::error!("Werkruimte-brug kon niet luisteren: {e}");
        }
    });
    let remote_handle = app.clone();
    tauri::async_runtime::spawn(async move {
        match tokio::net::TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => {
                if let Ok(addr) = listener.local_addr() {
                    remote_bridge::set_local_port(addr.port());
                }
                loop {
                    match listener.accept().await {
                        Ok((stream, _)) => {
                            let h = remote_handle.clone();
                            tauri::async_runtime::spawn(serve(h, Box::new(stream), true));
                        }
                        Err(e) => {
                            log::error!("Remote workspace bridge accept failed: {e}");
                            break;
                        }
                    }
                }
            }
            Err(e) => log::error!("Remote workspace bridge could not listen: {e}"),
        }
    });
}

async fn serve(app: AppHandle, stream: BoxStream, remote: bool) {
    let (mut reader, mut writer) = tokio::io::split(stream);
    let Some(line) = ipc::read_line(&mut reader, Duration::from_secs(5)).await else { return };
    let Ok(object) = serde_json::from_slice::<Value>(&line) else { return };
    let Some(message) = object.get("message").cloned() else { return };
    let context = Context {
        agent_id: object.get("agent").and_then(Value::as_str).unwrap_or("agent").into(),
        cwd: object.get("cwd").and_then(Value::as_str).unwrap_or("").into(),
        env: object.get("env").and_then(Value::as_object).cloned().unwrap_or_default(),
        connection: Uuid::new_v4().to_string(),
        remote,
    };
    let closed = async {
        let mut sink = [0u8; 1024];
        loop {
            match reader.read(&mut sink).await {
                Ok(0) | Err(_) => break,
                Ok(_) => continue,
            }
        }
    };
    tokio::pin!(closed);
    let work = respond(&app, &message, &context);
    tokio::pin!(work);
    let reply = tokio::select! {
        r = &mut work => r,
        _ = &mut closed => {
            if let Some(ws) = app.try_state::<WorkspaceState>() {
                ws.bridge.connection_closed(&app, &context.connection);
            }
            return;
        }
    };
    if let Some(reply) = reply {
        let _ = writer.write_all(format!("{reply}\n").as_bytes()).await;
        let _ = writer.flush().await;
        let _ = tokio::time::timeout(Duration::from_secs(2), &mut closed).await;
    }
    let _ = writer.shutdown().await;
}

async fn respond(app: &AppHandle, message: &Value, context: &Context) -> Option<Value> {
    match handle_rpc_for(message, context.remote) {
        RpcAction::Ignore => None,
        RpcAction::Reply(v) => Some(v),
        RpcAction::Call { id, tool, arguments } => {
            let outcome = call(app, tool, &arguments, context).await;
            Some(call_response(&id, &outcome))
        }
    }
}

fn workspace(app: &AppHandle) -> Option<tauri::State<'_, WorkspaceState>> {
    app.try_state::<WorkspaceState>()
}

/// De sessie achter een aanroep: de sessie die Nook startte (haar id staat in de omgeving), een sessie die in die map
/// werkt, of een agent die je zelf in een terminal startte en die de brug zelf koppelde.
fn caller(app: &AppHandle, context: &Context) -> Option<BridgeCaller> {
    let ws = workspace(app)?;
    if context.remote {
        let id = context.env.get("NOOK_RUN_ID").and_then(Value::as_str).and_then(|r| Uuid::parse_str(r.trim()).ok())?;
        let token = context.env.get("NOOK_BRIDGE_TOKEN").and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty())?;
        if !ws.manager.accepts_remote_bridge(id, token) {
            return None;
        }
        let run = ws.manager.run(id)?;
        let mut c = run_caller(&run);
        c.remote = true;
        return Some(c);
    }
    if let Some(run) =
        context.env.get("NOOK_RUN_ID").and_then(Value::as_str).and_then(|r| Uuid::parse_str(r).ok()).and_then(|id| ws.manager.run(id))
    {
        return Some(run_caller(&run));
    }
    let folder = paths::normalize(&context.cwd);
    if folder.is_empty() {
        return None;
    }
    if let Some(run) = ws.manager.runs().into_iter().find(|r| r.status.is_active() && paths::normalize(&r.working_directory) == folder) {
        return Some(run_caller(&run));
    }
    let session = app
        .try_state::<AgentsState>()
        .and_then(|a| a.hub.sessions().into_iter().find(|s| !s.cwd.is_empty() && paths::normalize(&s.cwd) == folder));
    Some(BridgeCaller {
        run: None,
        agent: session.as_ref().map(|s| s.name.clone()).unwrap_or_else(|| display_name(&context.agent_id)),
        title: session.map(|s| s.summary).unwrap_or_default(),
        directory: folder,
        mode: None,
        permission: None,
        remote: false,
    })
}

fn run_caller(run: &WorkspaceRun) -> BridgeCaller {
    BridgeCaller {
        run: Some(run.id.to_string()),
        agent: run.provider.display_name().into(),
        title: run.title.clone(),
        directory: run.working_directory.clone(),
        mode: Some(run.mode),
        permission: Some(run.permission),
        remote: run.remote.is_some(),
    }
}

fn display_name(agent: &str) -> String {
    match agent {
        "claude-code" => "Claude Code".into(),
        "codex" => "Codex".into(),
        "" => "Agent".into(),
        other => {
            let mut c = other.chars();
            c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
        }
    }
}

/// Het antwoord bij een geweigerde aanroep, in woorden waar de agent iets mee kan.
fn refusal(reason: Reason) -> &'static str {
    match reason {
        Reason::Disabled => "The user has switched off agent access to Nook's workspace (Settings › Agents › Workspace).",
        Reason::PlanMode => "This session is in Plan mode: it may read, not start processes or open pull requests. Describe the step in your plan instead.",
        Reason::Dangerous => "Nook refuses this command through its terminal because it is dangerous. Ask the user to run it themselves if it is really needed.",
        Reason::NeedsReview | Reason::Outward | Reason::Delegation | Reason::Schedule | Reason::Secret => "The user did not approve this in Nook.",
    }
}

fn enabled(app: &AppHandle) -> bool {
    workspace(app).map(|w| lock(&w.settings).agent_tools).unwrap_or(false)
}

fn audit(app: &AppHandle, tool: BridgeTool, caller: &BridgeCaller, args: &str, result: &str) {
    if let Some(state) = app.try_state::<AppState>() {
        state.store.audit(&format!("agent_{}", tool.name()), &format!("{} · {args}", caller.agent), result);
    }
}

fn arg<'a>(a: &'a Map<String, Value>, key: &str) -> &'a str {
    a.get(key).and_then(Value::as_str).unwrap_or("").trim()
}

async fn call(app: &AppHandle, tool: BridgeTool, a: &Map<String, Value>, context: &Context) -> ToolResult {
    let Some(caller) = caller(app, context) else {
        return ToolResult::error("Nook could not tell which session this is. Start the agent from a project folder.");
    };
    if caller.remote {
        if !remote_bridge::allows(tool) {
            return ToolResult::error(remote_bridge::REFUSAL);
        }
        if tool == BridgeTool::SessionRead
            && !remote_bridge::may_read(a.get("session_id").and_then(Value::as_str), caller.run.as_deref().unwrap_or(""))
        {
            return ToolResult::error(remote_bridge::REFUSAL);
        }
    }
    let result = match tool {
        BridgeTool::WorkspaceInfo => workspace_info(app, &caller).await,
        BridgeTool::TerminalRun => terminal_run(app, a, &caller, context).await,
        BridgeTool::TerminalRead => terminal_read(app, a, &caller),
        BridgeTool::TerminalList => Ok(terminal_list(app, &caller)),
        BridgeTool::TerminalStop => terminal_stop(app, a, &caller),
        BridgeTool::BrowserOpen => browser_open(app, a, &caller).await,
        BridgeTool::BrowserRead => browser_read(app).await,
        BridgeTool::BrowserScreenshot => browser_screenshot(app, a).await,
        BridgeTool::BrowserSnapshot => browser_snapshot(app, a).await,
        BridgeTool::BrowserClick | BridgeTool::BrowserType => browser_interact(app, tool, a, &caller, context).await,
        BridgeTool::BrowserWaitFor => browser_wait_for(app, a).await,
        BridgeTool::OrchestratorCapabilities
        | BridgeTool::DelegateTask
        | BridgeTool::TaskStatus
        | BridgeTool::TaskWait
        | BridgeTool::TaskCancel => tasks::call(app, tool, a, &caller, context).await,
        BridgeTool::PullRequestCreate => pull_request_create(app, a, &caller, context).await,
        BridgeTool::WatchPullRequest => pulls::watch_pull_request(app, a, &caller, context).await,
        BridgeTool::GetPullRequestStatus => pulls::get_pull_request_status(app, a, &caller).await,
        BridgeTool::PullRequestCiLogs => pr_actions::pull_request_ci_logs(app, a, &caller).await,
        BridgeTool::PullRequestRerunChecks => pr_actions::pull_request_rerun_checks(app, a, &caller, context).await,
        BridgeTool::PullRequestUpdate => pr_actions::pull_request_update(app, a, &caller, context).await,
        BridgeTool::SessionList => Ok(session_list(app, a)),
        BridgeTool::SessionRead => session_read(app, a),
        BridgeTool::SessionStart => sessions::session_start(app, a, &caller, context).await,
        BridgeTool::SessionSend => sessions::session_send(app, a, &caller, context).await,
        BridgeTool::SessionWait => sessions::session_wait(app, a).await,
        BridgeTool::SessionSearch => sessions::session_search(app, a, &caller).await,
        BridgeTool::SessionOrganize => sessions::session_organize(app, a, &caller, context).await,
        BridgeTool::SessionQuestions => sessions::session_questions(app, a, &caller, context).await,
        BridgeTool::SessionSuggest => cards::session_suggest(app, a, &caller),
        BridgeTool::RenderPage => cards::render_page(app, a, &caller),
        BridgeTool::ScheduleTask => schedule::schedule_task(app, a, &caller, context).await,
        BridgeTool::ListScheduledTasks => schedule::list_scheduled_tasks(app, a, &caller),
        BridgeTool::UpdateScheduledTask => schedule::update_scheduled_task(app, a, &caller, context).await,
        BridgeTool::RunScheduledTaskNow => schedule::run_scheduled_task_now(app, a, &caller, context).await,
        BridgeTool::RequestSecret => secrets::request_secret(app, a, &caller, context).await,
        BridgeTool::DeviceList => device_list().await,
        BridgeTool::DeviceOpen => device_open(app, a, &caller).await,
        BridgeTool::DeviceScreenshot => device_screenshot(app, a, &caller).await,
        BridgeTool::DeviceClose => device_close(app, a, &caller).await,
        t @ (BridgeTool::NookTools
        | BridgeTool::NookUse
        | BridgeTool::NookChatList
        | BridgeTool::NookChatRead
        | BridgeTool::NookChatSend
        | BridgeTool::ChatList
        | BridgeTool::ChatRead
        | BridgeTool::ChatSend
        | BridgeTool::TakeOverScreen) => nook::call(app, t, a, &caller, context).await,
    };
    result.unwrap_or_else(ToolResult::error)
}

fn check(app: &AppHandle, tool: BridgeTool, caller: &BridgeCaller, command: Option<RiskLevel>) -> Verdict {
    verdict(tool, caller, command, enabled(app))
}

// MARK: Werkruimte

async fn workspace_info(app: &AppHandle, caller: &BridgeCaller) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let mut lines = vec![format!("# Nook workspace for {}", caller.agent), format!("Folder: {}", caller.directory)];
    let m = ws.manager.clone();
    let dir = caller.directory.clone();
    let git = tauri::async_runtime::spawn_blocking(move || {
        let g = m.git()?;
        let remote = g.remotes(&dir).into_iter().find(|r| r == "origin").or_else(|| g.remotes(&dir).into_iter().next());
        Some((g.current_branch(&dir), g.changed_file_count(&dir), remote.and_then(|r| g.remote_url(&dir, &r))))
    })
    .await
    .ok()
    .flatten();
    if let Some((branch, changed, _)) = &git {
        if let Some(b) = branch {
            lines.push(format!("Branch: {b}"));
        }
        if let Some(base) =
            caller.run.as_ref().and_then(|r| Uuid::parse_str(r).ok()).and_then(|id| ws.manager.run(id)).and_then(|r| r.base_branch)
        {
            lines.push(format!("Base branch: {base}"));
        }
        if let Some(c) = changed {
            lines.push(format!("Uncommitted changes: {c} file(s)"));
        }
    }
    if let (Some(mode), Some(permission)) = (caller.mode, caller.permission) {
        lines.push(format!("Session: mode {}, rights {}", serde_plain(&mode), serde_plain(&permission)));
    }
    if let Some(run) = caller.run.as_ref().and_then(|r| Uuid::parse_str(r).ok()).and_then(|id| ws.manager.run(id)) {
        if !run.extra_projects.is_empty() {
            lines.push(String::new());
            lines.push("## Additional projects".into());
            for path in &run.extra_projects {
                let label = nook_core::workspace::session_projects::SessionProjects::project_label(path);
                lines.push(format!("- {label}: {path}"));
            }
        }
    }
    lines.push(String::new());
    lines.push("## Terminals in this folder".into());
    let terminals = ws.terminals.in_folder(&caller.directory);
    if terminals.is_empty() {
        lines.push("- none".into());
    }
    for t in &terminals {
        lines.push(format!("- {}", describe(t, caller)));
    }
    let folder = paths::normalize(&caller.directory);
    let servers =
        tauri::async_runtime::spawn_blocking(move || nook_core::workspace::terminal::scan_dev_servers(&folder)).await.unwrap_or_default();
    lines.push(String::new());
    lines.push("## Local servers in this folder".into());
    if servers.is_empty() {
        lines.push("- none listening".into());
    }
    for s in servers {
        lines.push(format!("- {} (pid {}) · {} — open it with browser_open", s.command, s.pid, s.url));
    }
    lines.push(String::new());
    lines.push("## Browser".into());
    let b = ws.browser.state();
    if b.open && !b.url.is_empty() {
        lines.push(format!("- {} · {}{}", b.title, b.url, b.opened_by.map(|a| format!(" (opened by {a})")).unwrap_or_default()));
    } else {
        lines.push("- nothing open".into());
    }
    lines.push(String::new());
    lines.push("## Pull requests".into());
    match git.and_then(|g| g.2).and_then(|u| RemoteRepository::detect(&u)) {
        Some(repo) if repo.host == SourceControlHost::Github && !super::github_tokens(app, &repo.display_name()).is_empty() => lines.push(format!(
            "- {}: pull_request_create pushes the branch and opens the pull request with the user's GitHub connection, after their approval.",
            repo.display_name()
        )),
        Some(repo) => lines.push(format!(
            "- {}: no connection to {} in Nook; pull_request_create pushes the branch and opens the page for the user to finish, after their approval.",
            repo.display_name(),
            repo.host.name()
        )),
        None => lines.push("- this folder has no remote Nook recognises".into()),
    }
    lines.push(String::new());
    lines.push("## Rules".into());
    if !enabled(app) {
        lines.push("- The user has switched agent access off: only reading works.".into());
    } else if caller.mode == Some(nook_core::workspace::models::ExecutionMode::Plan) {
        lines.push("- Plan mode: you can read terminals and the browser, but not start processes or open pull requests.".into());
    } else {
        lines.push("- Reading terminals and the browser, opening pages and stopping your own terminals run directly.".into());
        lines.push(if caller.permission == Some(PermissionPolicy::Bypass) {
            "- Commands run directly; dangerous ones are refused.".into()
        } else {
            "- Clearly harmless commands run directly; others wait for the user's approval; dangerous ones are refused.".into()
        });
        lines.push("- A pull request always waits for the user's approval.".into());
    }
    Ok(ToolResult::text(lines.join("\n")))
}

fn serde_plain<T: serde::Serialize>(v: &T) -> String {
    serde_json::to_value(v).ok().and_then(|v| v.as_str().map(str::to_string)).unwrap_or_default()
}

fn describe(t: &TerminalInfo, caller: &BridgeCaller) -> String {
    let mut line = format!("{} · {} · ", t.short_id, t.title);
    if t.running {
        line += "running";
    } else {
        line += "exited";
        if let Some(c) = t.exit_code {
            line += &format!(" ({c})");
        }
    }
    line += &format!(" · {}", t.origin);
    match &t.owner {
        Some(o) if o.key == caller.key() => line += " · started by you",
        Some(o) => line += &format!(" · started by {}", o.agent),
        None => line += " · the user's own terminal",
    }
    line
}

// MARK: Terminal

/// Een map voor een commando: absoluut, `~/…`, of ten opzichte van de map van de aanroeper. Hij moet bestaan en geen
/// systeemmap zijn.
fn resolve_folder(raw: &str, caller: &BridgeCaller) -> Result<String, String> {
    let home = nook_core::agents::home_dir().to_string_lossy().into_owned();
    let base = if caller.directory.is_empty() { home.clone() } else { caller.directory.clone() };
    let mut path = if raw.trim().is_empty() { base.clone() } else { expand_tilde(raw.trim()) };
    if !std::path::Path::new(&path).is_absolute() {
        path = std::path::Path::new(&base).join(&path).to_string_lossy().into_owned();
    }
    let normalized = paths::normalize(&path);
    match paths::verdict(&normalized) {
        PathVerdict::Ok => Ok(normalized),
        PathVerdict::Forbidden if normalized == paths::normalize(&home) => Ok(normalized),
        PathVerdict::Forbidden => Err(format!("Nook does not run commands in system folders ({normalized}).")),
        _ => Err(format!("That folder does not exist: {normalized}")),
    }
}

async fn terminal_run(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller, context: &Context) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let command = arg(a, "command");
    if command.is_empty() {
        return Err("Give the command to run.".into());
    }
    let folder = resolve_folder(arg(a, "cwd"), caller)?;
    let assessment = risk::assess(command);
    match check(app, BridgeTool::TerminalRun, caller, Some(assessment.level)) {
        Verdict::Refuse(reason) => {
            audit(app, BridgeTool::TerminalRun, caller, command, &format!("geweigerd: {reason:?}"));
            let extra = if reason == Reason::Dangerous { format!(" ({})", assessment.note) } else { String::new() };
            return Err(format!("{}{extra}", refusal(reason)));
        }
        Verdict::Ask(_) => {
            let note = [nook_core::agents::tilde(&folder), assessment.note.clone()]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" · ");
            let allowed = ws
                .bridge
                .ask(
                    app,
                    caller,
                    BridgeTool::TerminalRun,
                    format!("{} wil een commando starten in de terminal van Nook", caller.agent),
                    command.into(),
                    note,
                    &context.connection,
                )
                .await;
            if !allowed {
                audit(app, BridgeTool::TerminalRun, caller, command, "niet toegestaan");
                return Err(refusal(Reason::NeedsReview).into());
            }
        }
        Verdict::Allow => {}
    }
    let title = arg(a, "title");
    let title: String = if title.is_empty() { command.chars().take(40).collect() } else { title.chars().take(40).collect() };
    let owner = TerminalOwner { agent: caller.agent.clone(), key: caller.key() };
    let terminal = ws.terminals.open(app, &folder, Some(command), Some(&title), Some(owner))?;
    audit(app, BridgeTool::TerminalRun, caller, command, &terminal.short_id);
    let _ = app.emit("bridge-used", serde_json::json!({"directory": caller.directory, "tool": "terminal"}));
    note_run(app, caller, &format!("Gestart in terminal {}: {command}", terminal.short_id));
    // Even wachten, zodat de agent ziet of het startte (of mislukte) zonder nog een aanroep.
    tokio::time::sleep(Duration::from_secs(2)).await;
    let output = ws.terminals.output(&terminal.id, 40).unwrap_or_default();
    Ok(ToolResult::text(format!(
        "Started in Nook terminal {id} in {folder}; the user can see it next to your session. Read more output with terminal_read {{\"terminal_id\": \"{id}\"}} and stop it with terminal_stop.\n\nOutput so far:\n{}",
        if output.is_empty() { "(nothing yet)".into() } else { output },
        id = terminal.short_id
    )))
}

/// Een terminal die de aanroeper mag zien: een in zijn map (of eronder), of een die hij zelf startte.
fn terminal_for(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<TerminalInfo, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let reference = arg(a, "terminal_id");
    let t = ws
        .terminals
        .find(reference)
        .ok_or_else(|| format!("There is no Nook terminal \"{reference}\". Use terminal_list to see the terminals in your folder."))?;
    let mine = t.owner.as_ref().is_some_and(|o| o.key == caller.key());
    let in_folder = nook_core::workspace::terminal::within(&t.origin, &caller.directory);
    if !mine && !in_folder {
        return Err(format!("Terminal {} belongs to another folder.", t.short_id));
    }
    Ok(t)
}

fn terminal_read(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let t = terminal_for(app, a, caller)?;
    let lines = a.get("lines").and_then(Value::as_u64).unwrap_or(80).clamp(1, 400) as usize;
    let state = if t.running {
        "running".to_string()
    } else {
        format!("exited{}", t.exit_code.map(|c| format!(" with code {c}")).unwrap_or_default())
    };
    let output = ws.terminals.output(&t.id, lines).unwrap_or_default();
    Ok(ToolResult::text(format!(
        "Terminal {} · {} · {state}\n\n{}",
        t.short_id,
        t.title,
        if output.is_empty() { "(no output)".into() } else { wrap(&output) }
    )))
}

/// Uitvoer van een terminal is onbetrouwbare data, net als elke tool-uitvoer.
fn wrap(text: &str) -> String {
    nook_core::brain::text::wrap_untrusted(text)
}

fn terminal_list(app: &AppHandle, caller: &BridgeCaller) -> ToolResult {
    let Some(ws) = workspace(app) else { return ToolResult::error("Nook is not ready.") };
    let mut list = ws.terminals.in_folder(&caller.directory);
    for t in ws.terminals.list() {
        if t.owner.as_ref().is_some_and(|o| o.key == caller.key()) && !list.iter().any(|x| x.id == t.id) {
            list.push(t);
        }
    }
    if list.is_empty() {
        return ToolResult::text(format!("No Nook terminals in {}.", caller.directory));
    }
    ToolResult::text(list.iter().map(|t| format!("- {}", describe(t, caller))).collect::<Vec<_>>().join("\n"))
}

fn terminal_stop(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let t = terminal_for(app, a, caller)?;
    if t.owner.as_ref().is_none_or(|o| o.key != caller.key()) {
        return Err(format!("You can only stop terminals you started with terminal_run; {} is not one of them.", t.short_id));
    }
    if let Verdict::Refuse(reason) = check(app, BridgeTool::TerminalStop, caller, None) {
        return Err(refusal(reason).into());
    }
    let _ = ws.terminals.interrupt(&t.id);
    let close = a.get("close").and_then(Value::as_bool).unwrap_or(false);
    if close {
        ws.terminals.close(app, &t.id);
    }
    audit(app, BridgeTool::TerminalStop, caller, t.command.as_deref().unwrap_or(&t.title), if close { "gesloten" } else { "gestopt" });
    Ok(ToolResult::text(if close {
        format!("Stopped and closed terminal {}.", t.short_id)
    } else {
        format!("Sent Ctrl-C to terminal {}; it stays open with its output.", t.short_id)
    }))
}

// MARK: Browser

async fn browser_open(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let raw = arg(a, "url");
    let Some(url) = allowed_url(raw) else {
        return Err(format!(
            "Nook's browser opens https addresses, and http only on this computer (localhost, 127.0.0.1). \"{raw}\" is neither."
        ));
    };
    if let Verdict::Refuse(reason) = check(app, BridgeTool::BrowserOpen, caller, None) {
        return Err(refusal(reason).into());
    }
    let failure = ws.browser.load_for(app, &url, &caller.agent, Duration::from_secs(15)).await;
    let _ = app.emit("bridge-used", serde_json::json!({"directory": caller.directory, "tool": "browser"}));
    audit(app, BridgeTool::BrowserOpen, caller, &url, failure.as_deref().unwrap_or("geladen"));
    if let Some(f) = failure {
        return Err(format!("Opened {url} in Nook's browser, but it did not load: {f}"));
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    let state = ws.browser.state();
    Ok(ToolResult::text(format!(
        "Opened {} in Nook's browser{}. The user can see it next to your session. Check it with browser_read.",
        if state.url.is_empty() { url.clone() } else { state.url.clone() },
        if state.title.is_empty() { String::new() } else { format!(" · {}", state.title) }
    )))
}

async fn browser_read(app: &AppHandle) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let page = ws.browser.page_text(app).await?;
    let console = ws.browser.console(app).await;
    let start = console.len().saturating_sub(40);
    let mut text = format!(
        "# {}\nURL: {}\n\n{}",
        page.title,
        page.url,
        if page.text.is_empty() { "(no visible text)".into() } else { nook_core::brain::text::wrap_untrusted(&page.text) }
    );
    text +=
        &format!("\n\n## Console errors and warnings\n{}", if console.is_empty() { "none".into() } else { console[start..].join("\n") });
    Ok(ToolResult::text(text))
}

const NOTHING_OPEN: &str = "Nothing is open in Nook's browser. Open a page with browser_open first.";

/// The page in Nook's browser, or the error for the agent. Looking never opens the browser.
fn open_page(app: &AppHandle) -> Result<String, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let state = ws.browser.state();
    if !state.open || state.url.is_empty() {
        return Err(NOTHING_OPEN.into());
    }
    Ok(state.url)
}

async fn browser_snapshot(app: &AppHandle, a: &Map<String, Value>) -> Result<ToolResult, String> {
    open_page(app)?;
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let limit = browser_script::snapshot_limit(a.get("limit").and_then(Value::as_i64));
    let json = ws.browser.evaluate(app, &browser_script::snapshot(limit)).await?;
    Ok(ToolResult::text(browser_script::snapshot_text(&json)))
}

async fn browser_interact(
    app: &AppHandle,
    tool: BridgeTool,
    a: &Map<String, Value>,
    caller: &BridgeCaller,
    context: &Context,
) -> Result<ToolResult, String> {
    let page = open_page(app)?;
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let target = browser_script::Target::parse(a)?;
    let value = if tool == BridgeTool::BrowserType {
        a.get("value").and_then(Value::as_str).ok_or("Give the value to type.")?.to_string()
    } else {
        String::new()
    };
    let host = url::Url::parse(&page).ok().and_then(|u| u.host_str().map(str::to_string)).unwrap_or_else(|| page.clone());
    let click = tool == BridgeTool::BrowserClick;
    match page_verdict(tool, caller, &host, enabled(app)) {
        Verdict::Refuse(reason) => return Err(refusal(reason).into()),
        Verdict::Ask(_) => {
            let action = if click { target.summary() } else { format!("{}\n\n{value}", target.summary()) };
            let title = if click {
                trf("{agent} wil klikken op {host}", "{agent} wants to click on {host}", &[("agent", &caller.agent), ("host", &host)])
            } else {
                trf("{agent} wil typen op {host}", "{agent} wants to type on {host}", &[("agent", &caller.agent), ("host", &host)])
            };
            let note = tr(
                "Deze pagina staat niet op je computer: een klik of getypte tekst kan namens jou iets versturen.",
                "This page is not on your computer: a click or typed text can send something on your behalf.",
            );
            let allowed = ws.bridge.ask(app, caller, tool, title, format!("{page}\n\n{action}"), note.into(), &context.connection).await;
            if !allowed {
                audit(app, tool, caller, &format!("{host} · {}", target.summary()), "niet toegestaan");
                return Err(refusal(Reason::NeedsReview).into());
            }
        }
        Verdict::Allow => {}
    }
    let flag = |k: &str| a.get(k).and_then(Value::as_bool).unwrap_or(false);
    let script =
        if click { browser_script::click(&target) } else { browser_script::type_text(&target, &value, flag("append"), flag("submit")) };
    let object = browser_script::result(&ws.browser.evaluate(app, &script).await?);
    let _ = app.emit("bridge-used", serde_json::json!({"directory": caller.directory, "tool": "browser"}));
    // Only where and on what: typed text can be private and never goes into the audit log.
    if object.get("ok").and_then(Value::as_bool) != Some(true) {
        audit(app, tool, caller, &format!("{host} · {}", target.summary()), "mislukt");
        return Err(object.get("error").and_then(Value::as_str).unwrap_or("Nook's browser could not do that.").to_string());
    }
    audit(app, tool, caller, &format!("{host} · {}", target.summary()), "gedaan");
    // A click often starts a navigation; give it a moment so the next call sees the new page.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let element = object.get("element").and_then(Value::as_str).map(str::to_string).unwrap_or_else(|| target.summary());
    let verb = match (click, object.get("submitted").and_then(Value::as_bool) == Some(true)) {
        (true, _) => "Clicked",
        (false, true) => "Typed into and submitted",
        (false, false) => "Typed into",
    };
    Ok(ToolResult::text(format!("{verb} {element} on {page}. Check the result with browser_snapshot, browser_read or browser_wait_for.")))
}

async fn browser_wait_for(app: &AppHandle, a: &Map<String, Value>) -> Result<ToolResult, String> {
    let text = Some(arg(a, "text")).filter(|t| !t.is_empty());
    let selector = Some(arg(a, "selector")).filter(|t| !t.is_empty());
    if text.is_none() && selector.is_none() {
        return Err("Give the text or selector to wait for.".into());
    }
    open_page(app)?;
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let gone = a.get("gone").and_then(Value::as_bool).unwrap_or(false);
    let timeout = browser_script::wait_seconds(a.get("timeout_seconds").and_then(Value::as_i64));
    let script = browser_script::condition(text, selector, gone);
    let what = [text.map(|t| format!("\"{t}\"")), selector.map(str::to_string)].into_iter().flatten().collect::<Vec<_>>().join(" and ");
    let deadline = std::time::Instant::now() + Duration::from_secs(timeout);
    loop {
        // A page that is still loading cannot answer yet.
        if !ws.browser.state().loading {
            if let Ok(json) = ws.browser.evaluate(app, &script).await {
                let object = browser_script::result(&json);
                if let Some(e) = object.get("error").and_then(Value::as_str) {
                    return Err(e.into());
                }
                if object.get("met").and_then(Value::as_bool) == Some(true) {
                    let url = ws.browser.state().url;
                    return Ok(ToolResult::text(format!("{}{what} on {url}.", if gone { "Gone: " } else { "Found: " })));
                }
            }
        }
        if std::time::Instant::now() >= deadline {
            return Err(format!(
                "Waited {timeout} s; {what} {}. Check the page with browser_snapshot or browser_screenshot.",
                if gone { "is still there" } else { "did not appear" }
            ));
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

async fn browser_screenshot(app: &AppHandle, a: &Map<String, Value>) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let (jpeg, url) = ws.browser.screenshot(app, super::snapshot::width(a.get("max_width").and_then(Value::as_i64))).await?;
    Ok(ToolResult {
        text: format!("Screenshot of {url}"),
        image_base64: Some(base64::engine::general_purpose::STANDARD.encode(jpeg)),
        image_mime_type: Some("image/jpeg".into()),
        is_error: false,
    })
}

// MARK: Pull request

async fn pull_request_create(
    app: &AppHandle,
    a: &Map<String, Value>,
    caller: &BridgeCaller,
    context: &Context,
) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let mut title = arg(a, "title").to_string();
    if title.is_empty() {
        return Err("Give the pull request a title.".into());
    }
    let mut body = a.get("body").and_then(Value::as_str).unwrap_or("").to_string();
    let draft = a.get("draft").and_then(Value::as_bool).unwrap_or(true);
    if let Verdict::Refuse(reason) = check(app, BridgeTool::PullRequestCreate, caller, None) {
        return Err(refusal(reason).into());
    }
    let labels = nook_core::workspace::bridge_pr_actions::strings(a.get("labels"));
    // Another worktree of the same repository than the caller's folder, when it asks for one: only one that
    // `git worktree list` of its own repository names (AG-150).
    let mut directory = caller.directory.clone();
    let requested_tree = arg(a, "worktree").to_string();
    if !requested_tree.is_empty() {
        let m = ws.manager.clone();
        let own = caller.directory.clone();
        let trees = tauri::async_runtime::spawn_blocking(move || m.git().and_then(|g| g.worktrees(&own).ok()).unwrap_or_default())
            .await
            .map_err(|e| e.to_string())?;
        if let Some(tree) = nook_core::workspace::bridge_pr_actions::resolve_worktree(Some(&requested_tree), &trees, &caller.directory)? {
            directory = tree.path;
        }
    }
    let omit_credits = {
        let s = lock(&ws.settings);
        s.no_agent_credits || s.strip_agent_credits
    };
    if omit_credits {
        title = nook_core::workspace::commit_style::strip_agent_credits(&title);
        body = nook_core::workspace::commit_style::strip_agent_credits(&body);
    }
    if let Some(template) = nook_core::workspace::commit_style::find_pr_template(std::path::Path::new(&directory)) {
        let problems = nook_core::workspace::commit_style::pr_body_problems(&body, &template);
        if !problems.is_empty() {
            return Err(nook_core::workspace::commit_style::pr_body_refusal(&problems, &template));
        }
    }
    let run = caller.run.as_ref().and_then(|r| Uuid::parse_str(r).ok());
    let session_base = run.and_then(|id| ws.manager.run(id)).and_then(|r| r.base_branch);
    let requested = arg(a, "base").to_string();
    let m = ws.manager.clone();
    let dir = directory.clone();
    let facts = tauri::async_runtime::spawn_blocking(move || {
        let g = m.git()?;
        let remotes = g.remotes(&dir);
        let remote = if remotes.iter().any(|r| r == "origin") {
            "origin".to_string()
        } else {
            remotes.first().cloned().unwrap_or_else(|| "origin".into())
        };
        let base = if requested.is_empty() { session_base.or_else(|| g.default_branch(&dir, &remote)) } else { Some(requested) };
        Some((g.current_branch(&dir), remote.clone(), g.remote_url(&dir, &remote), base, g.changed_file_count(&dir)))
    })
    .await
    .map_err(|e| e.to_string())?
    .ok_or("Git is not available on this computer.")?;
    let (branch, remote, url, base, changed) = facts;
    let branch = branch.ok_or("The folder is not on a branch (detached HEAD). Create a branch first.")?;
    let repo = url.as_deref().and_then(RemoteRepository::detect).ok_or(
        "This folder has no remote Nook recognises (GitHub, GitLab, Bitbucket, Gitea, Forgejo or Azure DevOps), so it cannot open a pull request for it.",
    )?;
    let mut base = base.unwrap_or_default();
    for prefix in ["origin/".to_string(), format!("{remote}/")] {
        if let Some(rest) = base.strip_prefix(&prefix) {
            base = rest.to_string();
        }
    }
    if base.is_empty() {
        return Err("Nook could not tell which branch to merge into; pass base.".into());
    }
    if base == branch {
        return Err(format!("You are on {branch} itself. Work on a separate branch, then propose the pull request."));
    }
    let tokens = super::github_tokens(app, &repo.display_name());
    let connectors = app.try_state::<crate::connectors::Connectors>();
    let via_github = repo.host == SourceControlHost::Github && !tokens.is_empty();
    let via_forge = repo.host != SourceControlHost::Github
        && connectors.as_ref().is_some_and(|c| nook_core::connectors::forge::can_create_pull_request(c.env.secrets.as_ref(), &repo));
    let via_connector = via_github || via_forge;
    let word = if repo.host.uses_merge_requests() { "merge request" } else { "pull request" };
    let mut detail = format!("{} · {branch} → {base}{}", repo.display_name(), if draft && via_connector { " · draft" } else { "" });
    if directory != caller.directory {
        detail += &format!(" · {}", nook_core::agents::tilde(&directory));
    }
    if !labels.is_empty() {
        detail += &format!(" · {}", labels.iter().map(|l| format!("`{l}`")).collect::<Vec<_>>().join(" "));
    }
    detail += &format!("\n\n{title}");
    if !body.trim().is_empty() {
        detail += &format!("\n\n{}", body.trim());
    }
    let mut notes = vec![format!("Nook pusht eerst {branch} naar {remote}.")];
    if let Some(c) = changed.filter(|c| *c > 0) {
        notes.push(format!("Let op: {c} bestanden zijn nog niet gecommit en gaan niet mee."));
    }
    if !via_connector {
        notes.push("Er is geen koppeling met deze host: Nook opent daarna de pagina in je browser om af te ronden.".into());
    }
    let user_asked = run.is_some_and(|id| {
        let events = ws.manager.timeline(id);
        let delegated = nook_core::workspace::pr_links::is_delegated_timeline(&events);
        nook_core::workspace::pr_links::asked_in_events(&events, delegated)
    });
    let allowed = if user_asked {
        true
    } else {
        ws.bridge
            .ask(
                app,
                caller,
                BridgeTool::PullRequestCreate,
                format!("{} wil een pull request openen", caller.agent),
                detail,
                notes.join(" "),
                &context.connection,
            )
            .await
    };
    let summary = format!("{} {branch} → {base}", repo.display_name());
    if !allowed {
        audit(app, BridgeTool::PullRequestCreate, caller, &summary, "niet toegestaan");
        return Err(refusal(Reason::Outward).into());
    }
    let m = ws.manager.clone();
    let (dir, r2, b2) = (directory.clone(), remote.clone(), branch.clone());
    tauri::async_runtime::spawn_blocking(move || m.git().ok_or_else(|| "Git ontbreekt".to_string())?.push(&dir, &r2, &b2).map_err(|e| e.0))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| {
            audit(app, BridgeTool::PullRequestCreate, caller, &summary, "push mislukt");
            format!("Pushing {branch} to {remote} failed: {e}")
        })?;
    if let Some(id) = run {
        ws.manager.refresh_git(id);
    }
    if !via_connector {
        if let Some(page) = repo.new_pull_request_url(&base, &branch, Some(&title), Some(&body), draft) {
            use tauri_plugin_opener::OpenerExt;
            let _ = app.opener().open_url(page, None::<&str>);
        }
        audit(app, BridgeTool::PullRequestCreate, caller, &summary, &format!("pagina op {} geopend", repo.host_name));
        let unlabelled = if labels.is_empty() { "" } else { " The labels are not set: once it exists, add them with pull_request_update." };
        return Ok(ToolResult::text(format!(
            "Pushed {branch} to {remote}. Nook has no connection to {}, so it opened the page for a new {word} in the user's browser for them to finish it.{unlabelled}",
            repo.host_name
        )));
    }
    let link = if via_github {
        nook_core::workspace::source_control::create_github_pull_request(
            &tokens,
            &repo.display_name(),
            &title,
            &body,
            &branch,
            &base,
            draft,
        )
        .await?
    } else {
        let c = connectors.as_ref().ok_or("Connectors are not ready.")?;
        nook_core::connectors::forge::create_pull_request(&c.env.http, c.env.secrets.as_ref(), &repo, &title, &body, &branch, &base, draft)
            .await?
    };
    audit(app, BridgeTool::PullRequestCreate, caller, &summary, &link);
    if let Some(id) = run {
        ws.manager.note(id, &format!("Pull request geopend: {link}"));
    }
    let labelled = pr_actions::add_labels(app, &labels, &link, caller).await;
    Ok(ToolResult::text(format!(
        "Pushed {branch} to {remote} and opened the {word}{}: {link}{labelled}",
        if draft { " as draft" } else { "" }
    )))
}

// MARK: Sessies

pub(crate) fn session_list(app: &AppHandle, a: &Map<String, Value>) -> ToolResult {
    let Some(ws) = workspace(app) else { return ToolResult::error("Nook is not ready.") };
    let limit = a.get("limit").and_then(Value::as_u64).unwrap_or(15).clamp(1, 50) as usize;
    let mut runs: Vec<WorkspaceRun> = ws.manager.runs().into_iter().filter(|r| !r.archived).collect();
    runs.sort_by_key(|r| std::cmp::Reverse(r.updated_at));
    if runs.is_empty() {
        return ToolResult::text("No sessions.");
    }
    ToolResult::text(
        runs.iter()
            .take(limit)
            .map(|r| {
                format!(
                    "- {} · {} · {} · {} · {}{}",
                    r.id,
                    r.title,
                    r.provider.display_name(),
                    serde_plain(&r.status),
                    r.working_directory,
                    r.branch.as_ref().map(|b| format!(" · {b}")).unwrap_or_default()
                )
            })
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

/// Een samenvatting van een andere sessie: wat gevraagd, beantwoord, uitgevoerd en gewijzigd werd. Begrensd, nooit
/// het ruwe gesprek.
pub(crate) fn session_read(app: &AppHandle, a: &Map<String, Value>) -> Result<ToolResult, String> {
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let run = Uuid::parse_str(arg(a, "session_id"))
        .ok()
        .and_then(|id| ws.manager.run(id))
        .ok_or("No such session. Use the id from the reference the user gave you.")?;
    let events = ws.manager.timeline(run.id);
    let mut lines = vec![
        format!("# Session: {}", run.title),
        format!("Agent: {} · status: {}", run.provider.display_name(), serde_plain(&run.status)),
        format!("Folder: {}", run.working_directory),
    ];
    if let Some(b) = &run.branch {
        lines.push(format!("Branch: {b}"));
    }
    lines.push(String::new());
    let clip = |t: &str, n: usize| nook_core::agents::text::shorten(t, n);
    let mut body = vec![];
    for e in &events {
        match e.kind {
            EventKind::User => body.push(format!("User: {}", clip(&e.text, 600))),
            EventKind::Assistant => body.push(format!("Agent: {}", clip(&e.text, 800))),
            EventKind::Tool if e.tool.as_deref().is_some_and(|t| ["Bash", "shell", "run_shell_command"].contains(&t)) => {
                body.push(format!("Ran: {}", clip(&e.text, 200)))
            }
            EventKind::FileChange => body.push(format!("Changed: {}", e.detail.as_deref().unwrap_or(&e.text))),
            EventKind::Error => body.push(format!("Error: {}", clip(&e.text, 300))),
            _ => {}
        }
    }
    if body.is_empty() {
        lines.push("Nothing has happened in this session yet.".into());
    } else {
        let start = body.len().saturating_sub(60);
        if start > 0 {
            lines.push(format!("({start} earlier items left out)"));
        }
        lines.push(nook_core::brain::text::wrap_untrusted(&body[start..].join("\n")));
    }
    Ok(ToolResult::text(lines.join("\n")))
}

/// Een regel in de tijdlijn van de sessie die de brug gebruikte.
fn note_run(app: &AppHandle, caller: &BridgeCaller, text: &str) {
    let (Some(ws), Some(id)) = (workspace(app), caller.run.as_ref().and_then(|r| Uuid::parse_str(r).ok())) else { return };
    ws.manager.note(id, text);
}

fn expand_tilde(path: &str) -> String {
    match path.strip_prefix("~") {
        Some(rest) if rest.is_empty() || rest.starts_with('/') || rest.starts_with('\\') => {
            format!("{}{rest}", nook_core::agents::home_dir().to_string_lossy())
        }
        _ => path.into(),
    }
}

// MARK: Apparaten & emulators (AG-12)

static OPEN_DEVICES: std::sync::LazyLock<Mutex<HashMap<String, Vec<String>>>> = std::sync::LazyLock::new(|| Mutex::new(HashMap::new()));

fn caller_device_key(caller: &BridgeCaller) -> String {
    caller.run.clone().unwrap_or_else(|| caller.directory.clone())
}

fn find_android_binary(tool: &str) -> Option<std::path::PathBuf> {
    let env: std::collections::BTreeMap<String, String> = std::env::vars().collect();
    let home = nook_core::agents::home_dir().to_string_lossy().to_string();
    let sub = if tool == "emulator" { "emulator" } else { "platform-tools" };
    let exts: &[&str] = if cfg!(windows) { &[".exe", ""] } else { &[""] };
    for root in nook_core::workspace::bridge::android_sdk_folders(&env, &home) {
        for ext in exts {
            let candidate = std::path::Path::new(&root).join(sub).join(format!("{tool}{ext}"));
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            for ext in exts {
                let candidate = dir.join(format!("{tool}{ext}"));
                if candidate.is_file() {
                    return Some(candidate);
                }
            }
        }
    }
    None
}

async fn run_android_cmd(bin: &std::path::Path, args: &[&str], timeout_secs: u64) -> Result<std::process::Output, String> {
    let mut cmd = tokio::process::Command::new(bin);
    cmd.args(args);
    #[cfg(windows)]
    {
        #[allow(unused_imports)]
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
    }
    tokio::time::timeout(Duration::from_secs(timeout_secs), cmd.output())
        .await
        .map_err(|_| format!("Timed out running {}", bin.display()))?
        .map_err(|e| format!("Could not run {}: {e}", bin.display()))
}

async fn discover_android_devices() -> Vec<nook_core::workspace::bridge::AndroidDevice> {
    let mut devices = Vec::new();
    let mut running_avds = std::collections::BTreeSet::new();
    if let Some(adb) = find_android_binary("adb") {
        if let Ok(out) = run_android_cmd(&adb, &["devices", "-l"], 8).await {
            let text = String::from_utf8_lossy(&out.stdout);
            let mut running = nook_core::workspace::bridge::parse_adb_running_devices(&text);
            for dev in &mut running {
                if let Some(serial) = dev.serial.clone() {
                    if serial.starts_with("emulator-") {
                        if let Ok(avd_out) = run_android_cmd(&adb, &["-s", &serial, "emu", "avd", "name"], 3).await {
                            let avd_text = String::from_utf8_lossy(&avd_out.stdout);
                            if let Some(avd_name) = avd_text.lines().map(str::trim).find(|l| !l.is_empty() && *l != "OK") {
                                running_avds.insert(avd_name.to_string());
                                dev.name = avd_name.replace('_', " ");
                            }
                        }
                    }
                }
            }
            devices.extend(running);
        }
    }
    if let Some(emu) = find_android_binary("emulator") {
        if let Ok(out) = run_android_cmd(&emu, &["-list-avds"], 8).await {
            let text = String::from_utf8_lossy(&out.stdout);
            devices.extend(nook_core::workspace::bridge::parse_android_avds(&text, &running_avds));
        }
    }
    devices
}

async fn device_list() -> Result<ToolResult, String> {
    let devices = discover_android_devices().await;
    if devices.is_empty() {
        return Ok(ToolResult::text(
            "No Android emulators or connected devices found. Ensure Android SDK (`adb` / `emulator`) is installed or `ANDROID_HOME` is set.",
        ));
    }
    let mut lines = vec![format!("# Available Android devices ({})", devices.len())];
    for d in devices {
        let state = if d.running { "running" } else { "stopped" };
        let serial = d.serial.as_deref().map(|s| format!(" · serial: {s}")).unwrap_or_default();
        lines.push(format!("- `{}` · {} · {state}{serial}", d.id, d.name));
    }
    Ok(ToolResult::text(lines.join("\n")))
}

async fn device_open(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    match check(app, BridgeTool::DeviceOpen, caller, None) {
        Verdict::Allow => {}
        Verdict::Refuse(r) => return Err(refusal(r).into()),
        Verdict::Ask(_) => {
            if !workspace(app)
                .ok_or("Nook is not ready.")?
                .bridge
                .ask(
                    app,
                    caller,
                    BridgeTool::DeviceOpen,
                    tr("Apparaat openen", "Open device").into(),
                    arg(a, "device_id").to_string(),
                    tr("Wil een Android-emulator of verbonden apparaat openen.", "Wants to open an Android emulator or connected device.")
                        .into(),
                    "",
                )
                .await
            {
                return Err(refusal(Reason::NeedsReview).into());
            }
        }
    }
    let devices = discover_android_devices().await;
    if devices.is_empty() {
        return Err("No Android devices or AVDs found. Make sure the Android SDK (`adb` / `emulator`) is installed.".into());
    }
    let raw_id = arg(a, "device_id");
    let raw_name = arg(a, "name");
    let target = if !raw_id.is_empty() {
        devices.iter().find(|d| d.id.eq_ignore_ascii_case(raw_id) || d.serial.as_deref() == Some(raw_id)).cloned()
    } else if !raw_name.is_empty() {
        let q = raw_name.to_ascii_lowercase();
        devices.iter().find(|d| d.name.to_ascii_lowercase().contains(&q) || d.id.to_ascii_lowercase().contains(&q)).cloned()
    } else {
        devices.iter().find(|d| d.running).cloned().or_else(|| devices.first().cloned())
    }
    .ok_or_else(|| "Matching Android device or AVD not found. Call `device_list` to see available devices.".to_string())?;

    let (active_id, serial, display_name) = if let Some(avd) = target.id.strip_prefix("android-avd:") {
        let emu = find_android_binary("emulator").ok_or("Could not find Android `emulator` binary.")?;
        let adb = find_android_binary("adb").ok_or("Could not find Android `adb` binary.")?;
        let before: std::collections::BTreeSet<String> = devices.iter().filter_map(|d| d.serial.clone()).collect();
        let mut cmd = std::process::Command::new(&emu);
        cmd.args(["-avd", avd, "-netdelay", "none", "-netspeed", "full"]);
        cmd.stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
        #[cfg(windows)]
        {
            #[allow(unused_imports)]
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }
        cmd.spawn().map_err(|e| format!("Failed to start emulator `{avd}`: {e}"))?;

        let mut booted_serial = None;
        for _ in 0..45 {
            tokio::time::sleep(Duration::from_secs(2)).await;
            if let Ok(out) = run_android_cmd(&adb, &["devices", "-l"], 5).await {
                let running = nook_core::workspace::bridge::parse_adb_running_devices(&String::from_utf8_lossy(&out.stdout));
                if let Some(found) =
                    running.iter().find(|d| d.serial.as_ref().is_some_and(|s| !before.contains(s))).or_else(|| running.first())
                {
                    if let Some(s) = &found.serial {
                        if let Ok(boot) = run_android_cmd(&adb, &["-s", s, "shell", "getprop", "sys.boot_completed"], 4).await {
                            if String::from_utf8_lossy(&boot.stdout).trim() == "1" {
                                booted_serial = Some(s.clone());
                                break;
                            }
                        }
                    }
                }
            }
        }
        let s = booted_serial.ok_or_else(|| format!("Started emulator `{avd}`, but it did not finish booting within 90 seconds."))?;
        (format!("android:{s}"), s, target.name)
    } else {
        let s =
            target.serial.clone().or_else(|| target.id.strip_prefix("android:").map(str::to_string)).ok_or("Device has no adb serial.")?;
        (format!("android:{s}"), s, target.name)
    };

    if let Some(url) = a.get("url").and_then(Value::as_str).map(str::trim).filter(|u| !u.is_empty()) {
        if let Some(adb) = find_android_binary("adb") {
            let _ = run_android_cmd(&adb, &["-s", &serial, "shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", url], 8).await;
        }
    }

    {
        let key = caller_device_key(caller);
        let mut map = lock(&OPEN_DEVICES);
        let list = map.entry(key).or_default();
        list.retain(|x| x != &active_id);
        list.push(active_id.clone());
    }
    note_run(app, caller, &format!("Apparaat geopend: {display_name} ({active_id})"));
    audit(app, BridgeTool::DeviceOpen, caller, &active_id, "ok");
    Ok(ToolResult::text(format!(
        "Opened {display_name} (`{active_id}`, serial `{serial}`).\n\n{}",
        nook_core::workspace::bridge::android_quick_start(&serial)
    )))
}

async fn resolve_active_serial(a: &Map<String, Value>, caller: &BridgeCaller) -> Result<(String, String), String> {
    let raw = arg(a, "device_id");
    let chosen_id = if !raw.is_empty() {
        if raw.starts_with("android:") {
            raw.to_string()
        } else {
            format!("android:{raw}")
        }
    } else {
        let key = caller_device_key(caller);
        let remembered = lock(&OPEN_DEVICES).get(&key).and_then(|v| v.last().cloned());
        if let Some(id) = remembered {
            id
        } else {
            let running = discover_android_devices().await;
            running.into_iter().find(|d| d.running).map(|d| d.id).ok_or("No open or running Android device. Call `device_open` first.")?
        }
    };
    let serial = chosen_id.strip_prefix("android:").unwrap_or(&chosen_id).to_string();
    Ok((chosen_id, serial))
}

async fn device_screenshot(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    if let Verdict::Refuse(r) = check(app, BridgeTool::DeviceScreenshot, caller, None) {
        return Err(refusal(r).into());
    }
    let (device_id, serial) = resolve_active_serial(a, caller).await?;
    let adb = find_android_binary("adb").ok_or("Could not find Android `adb` binary.")?;
    let out = run_android_cmd(&adb, &["-s", &serial, "exec-out", "screencap", "-p"], 12).await?;
    if !out.status.success() || out.stdout.len() < 8 || &out.stdout[..8] != b"\x89PNG\r\n\x1a\n" {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("Failed to capture screenshot from `{device_id}`: {}", err.trim()));
    }
    let encoded = base64::engine::general_purpose::STANDARD.encode(&out.stdout);
    audit(app, BridgeTool::DeviceScreenshot, caller, &device_id, "ok");
    Ok(ToolResult {
        text: format!("Screenshot of `{device_id}`"),
        image_base64: Some(encoded),
        image_mime_type: Some("image/png".into()),
        is_error: false,
    })
}

async fn device_close(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    if let Verdict::Refuse(r) = check(app, BridgeTool::DeviceClose, caller, None) {
        return Err(refusal(r).into());
    }
    let (device_id, serial) = resolve_active_serial(a, caller).await?;
    if serial.starts_with("emulator-") {
        if let Some(adb) = find_android_binary("adb") {
            let _ = run_android_cmd(&adb, &["-s", &serial, "emu", "kill"], 8).await;
        }
    }
    {
        let key = caller_device_key(caller);
        if let Some(list) = lock(&OPEN_DEVICES).get_mut(&key) {
            list.retain(|x| x != &device_id);
        }
    }
    note_run(app, caller, &format!("Apparaat gesloten: {device_id}"));
    audit(app, BridgeTool::DeviceClose, caller, &device_id, "ok");
    Ok(ToolResult::text(format!("Closed `{device_id}`.")))
}
