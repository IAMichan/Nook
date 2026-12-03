//! Codex through `codex app-server` (`CodexAppServer.swift` on the Mac): newline-delimited JSON-RPC over stdin/stdout.
//! Compared with `codex exec --json` this gives approvals for commands and file changes in Nook's approval card, Codex's
//! questions, steering a running turn, live text and reasoning, and the context window. One process per turn: the
//! conversation goes on with `thread/resume`, so a session continues after a restart of Nook just the same.

use std::collections::HashMap;

use serde_json::{json, Value};

use super::bridge::SERVER_NAME;
use super::command::{CommandInput, LaunchSpec};
use super::driver::{self, Driver, DriverEvent, Message, RpcId, Step, Wire};
use super::models::{ExecutionMode, PermissionPolicy, TurnUsage};
use super::parsers::{number, ClaudeEvent, ClaudeTurnResult, TokenCounts};
use crate::i18n::tr;

const WIRE: Wire = Wire { jsonrpc: false };

/// The process and its driver for one turn.
pub fn launch(input: &CommandInput) -> (LaunchSpec, CodexDriver) {
    let mut environment = input.account_environment.clone();
    environment.insert("NOOK_RUN_ID".into(), input.run_id.clone());
    let mut driver = CodexDriver::new(input);
    let first = driver.initialize();
    let spec = LaunchSpec {
        executable: input.executable.clone(),
        arguments: vec!["app-server".into()],
        extra_environment: environment,
        working_directory: input.working_directory.clone(),
        initial_input: vec![first],
        keeps_input_open: true,
        ..Default::default()
    };
    (spec, driver)
}

/// The approval policy and sandbox for a turn.
pub fn policy(mode: ExecutionMode, permission: PermissionPolicy) -> (&'static str, Value) {
    policy_with_roots(mode, permission, None, &[])
}

/// The approval policy and sandbox for a turn, including `writableRoots` when additional project directories are attached.
pub fn policy_with_roots(
    mode: ExecutionMode,
    permission: PermissionPolicy,
    cwd: Option<&str>,
    additional_directories: &[String],
) -> (&'static str, Value) {
    if mode == ExecutionMode::Plan {
        return ("untrusted", json!({"type": "readOnly"}));
    }
    match permission {
        PermissionPolicy::Ask => ("untrusted", json!({"type": "readOnly"})),
        PermissionPolicy::AcceptEdits => {
            let extras: Vec<&str> = additional_directories.iter().map(|s| s.trim()).filter(|s| !s.is_empty()).collect();
            if extras.is_empty() {
                return ("on-request", json!({"type": "workspaceWrite"}));
            }
            let mut seen = std::collections::HashSet::new();
            let mut roots = Vec::new();
            for raw in cwd.into_iter().filter(|s| !s.trim().is_empty()).chain(extras) {
                let resolved = std::fs::canonicalize(raw).map(|p| p.to_string_lossy().into_owned()).unwrap_or_else(|_| raw.to_string());
                if seen.insert(resolved.clone()) {
                    roots.push(resolved);
                }
            }
            if roots.is_empty() {
                ("on-request", json!({"type": "workspaceWrite"}))
            } else {
                ("on-request", json!({"type": "workspaceWrite", "writableRoots": roots}))
            }
        }
        PermissionPolicy::Bypass => ("never", json!({"type": "dangerFullAccess"})),
    }
}

#[derive(Debug, Clone, PartialEq)]
enum Call {
    Initialize,
    Thread { resuming: bool },
    Rollback,
    Revert,
    Turn,
    McpStatus(Option<String>),
    McpOAuth(String),
    McpApp(String),
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum ApprovalKind {
    Command,
    FileChange,
    LegacyCommand,
    LegacyPatch,
    McpTool,
}

struct Question {
    rpc: RpcId,
    /// Question text → Codex's id for it.
    ids: Vec<(String, String)>,
}

pub struct CodexDriver {
    next: i64,
    calls: HashMap<i64, Call>,
    cwd: String,
    additional_directories: Vec<String>,
    model: String,
    mode: ExecutionMode,
    permission: PermissionPolicy,
    effort: Option<String>,
    prompt: String,
    instructions: String,
    resume: Option<String>,
    pending_rollback: Option<super::rollback::PendingRollback>,
    mcp_servers: Option<Value>,
    mcp_app_contexts: Vec<(String, String)>,
    thread: Option<String>,
    turn: Option<String>,
    turn_counted: bool,
    approvals: HashMap<String, (RpcId, ApprovalKind)>,
    questions: HashMap<String, Question>,
    /// Reasoning items that already streamed (the first delta starts a new block).
    reasoning: Vec<String>,
    usage_seen: u64,
    context_window: Option<u64>,
    last_error: Option<String>,
    finished: bool,
}

impl CodexDriver {
    pub fn new(input: &CommandInput) -> Self {
        let mcp_servers = input.bridge.as_ref().map(|b| {
            json!({SERVER_NAME: {"command": b.script, "args": ["--agent", "codex"], "env": b.server_env(&input.run_id), "tool_timeout_sec": 900}})
        });
        Self {
            next: 1,
            calls: HashMap::new(),
            cwd: input.working_directory.clone(),
            additional_directories: input.additional_directories.clone(),
            model: input.model.trim().into(),
            mode: input.mode,
            permission: input.permission,
            effort: input.effort.clone().filter(|e| !e.is_empty()),
            prompt: input.prompt.clone(),
            instructions: driver::instructions(input),
            resume: input.resume_session_id.clone().filter(|s| !s.is_empty()),
            pending_rollback: input.pending_rollback.clone().filter(|p| p.is_codex() && p.num_turns > 0),
            mcp_servers,
            mcp_app_contexts: input.mcp_app_contexts.clone(),
            thread: None,
            turn: None,
            turn_counted: false,
            approvals: HashMap::new(),
            questions: HashMap::new(),
            reasoning: vec![],
            usage_seen: 0,
            context_window: None,
            last_error: None,
            finished: false,
        }
    }

    fn request(&mut self, call: Call, method: &str, params: Value) -> String {
        let id = driver::next_id(&mut self.next);
        self.calls.insert(id, call);
        WIRE.request(id, method, params)
    }

    fn initialize(&mut self) -> String {
        self.request(
            Call::Initialize,
            "initialize",
            json!({
                "clientInfo": {"name": "nook", "title": "Nook", "version": env!("CARGO_PKG_VERSION")},
                // Nook reads changes from git, not from the per-turn diff stream.
                "capabilities": {"experimentalApi": true, "optOutNotificationMethods": ["turn/diff/updated"]}
            }),
        )
    }

    fn open_thread(&mut self, resume: Option<String>) -> String {
        let mut config = json!({"tools.update_plan.enabled": true, "mcp_optional_startup_grace_ms": 10_000});
        if let Some(servers) = &self.mcp_servers {
            config["mcp_servers"] = servers.clone();
        }
        let mut params = json!({"cwd": self.cwd, "config": config});
        if !self.model.is_empty() {
            params["model"] = json!(self.model);
        }
        if !self.instructions.is_empty() {
            params["developerInstructions"] = json!(self.instructions);
        }
        let resuming = resume.is_some();
        let method = if let Some(thread) = resume {
            params["threadId"] = json!(thread);
            params["excludeTurns"] = json!(true);
            "thread/resume"
        } else {
            "thread/start"
        };
        self.request(Call::Thread { resuming }, method, params)
    }

    fn start_turn(&mut self) -> String {
        let (approval, sandbox) = policy_with_roots(self.mode, self.permission, Some(&self.cwd), &self.additional_directories);
        let text = if self.mode == ExecutionMode::Plan { format!("{}\n\n{}", driver::PLAN_ONLY, self.prompt) } else { self.prompt.clone() };
        let mut params = json!({
            "threadId": self.thread.clone().unwrap_or_default(),
            "input": [{"type": "text", "text": text}],
            "cwd": self.cwd,
            // Some model catalogues default summaries to none; ask every turn so the timeline shows the reasoning.
            "summary": "detailed",
            "approvalPolicy": approval,
            "sandboxPolicy": sandbox,
        });
        if !self.model.is_empty() {
            params["model"] = json!(self.model);
        }
        if let Some(effort) = &self.effort {
            params["effort"] = json!(effort);
        }
        if let Some(additional) = super::mcp_apps::codex_additional_context(&self.mcp_app_contexts) {
            params["additionalContext"] = additional;
        }
        self.request(Call::Turn, "turn/start", params)
    }

    fn finish(&mut self, step: &mut Step, failed: bool, subtype: &str, text: String, duration: Option<f64>) {
        if self.finished {
            return;
        }
        self.finished = true;
        let usage = TurnUsage { context_window: self.context_window, duration_seconds: duration, ..Default::default() };
        step.event(ClaudeEvent::Result(ClaudeTurnResult {
            is_error: failed,
            subtype: subtype.into(),
            text,
            session_id: self.thread.clone(),
            usage,
            ..Default::default()
        }));
    }

    fn response(&mut self, step: &mut Step, call: Call, result: Value, error: Option<String>) {
        match (call, error) {
            (Call::Initialize, None) => {
                step.replies.push(WIRE.notification("initialized", json!({})));
                let resume = self.resume.clone();
                let line = self.open_thread(resume);
                step.replies.push(line);
            }
            (Call::Thread { resuming: true }, Some(e)) if driver::session_gone(&e) => {
                self.pending_rollback = None;
                step.events.push(DriverEvent::System(driver::no_load_note(super::models::RunProvider::Codex)));
                let line = self.open_thread(None);
                step.replies.push(line);
            }
            (Call::Thread { .. }, None) => {
                let thread = result.pointer("/thread/id").and_then(Value::as_str).map(str::to_string);
                let Some(thread) = thread.or_else(|| self.resume.clone()) else {
                    return self.finish(step, true, "error", tr("Codex startte geen gesprek.", "Codex started no thread.").into(), None);
                };
                self.thread = Some(thread.clone());
                let model = result.get("model").and_then(Value::as_str).map(str::to_string);
                step.event(ClaudeEvent::Initialized { session_id: thread.clone(), model });
                if let Some(pending) =
                    self.pending_rollback.as_ref().filter(|p| p.thread_id.as_deref() == Some(thread.as_str()) && p.num_turns > 0)
                {
                    let num_turns = pending.num_turns;
                    let line = self.request(Call::Rollback, "thread/rollback", json!({"threadId": thread, "numTurns": num_turns}));
                    step.replies.push(line);
                } else {
                    let line = self.start_turn();
                    step.replies.push(line);
                    let status = self.request(
                        Call::McpStatus(None),
                        "mcpServerStatus/list",
                        json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
                    );
                    step.replies.push(status);
                }
            }
            (Call::Rollback, None) => {
                self.pending_rollback = None;
                step.events.push(DriverEvent::RollbackApplied);
                let line = self.start_turn();
                step.replies.push(line);
                if let Some(thread) = self.thread.clone() {
                    let status = self.request(
                        Call::McpStatus(None),
                        "mcpServerStatus/list",
                        json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
                    );
                    step.replies.push(status);
                }
            }
            (Call::Rollback, Some(e)) => {
                let unsupported = {
                    let lower = e.to_lowercase();
                    lower.contains("method not found")
                        || lower.contains("unknown method")
                        || lower.contains("unsupported")
                        || lower.contains("-32601")
                };
                if unsupported {
                    if let (Some(thread), Some(before)) =
                        (self.thread.clone(), self.pending_rollback.as_ref().and_then(|p| p.before_turn_id.clone()))
                    {
                        let line = self.request(Call::Revert, "thread/revert", json!({"threadId": thread, "beforeTurnId": before}));
                        step.replies.push(line);
                        return;
                    }
                }
                self.pending_rollback = None;
                step.events.push(DriverEvent::RollbackFailed(e));
                let line = self.start_turn();
                step.replies.push(line);
                if let Some(thread) = self.thread.clone() {
                    let status = self.request(
                        Call::McpStatus(None),
                        "mcpServerStatus/list",
                        json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
                    );
                    step.replies.push(status);
                }
            }
            (Call::Revert, None) => {
                self.pending_rollback = None;
                step.events.push(DriverEvent::RollbackApplied);
                let line = self.start_turn();
                step.replies.push(line);
                if let Some(thread) = self.thread.clone() {
                    let status = self.request(
                        Call::McpStatus(None),
                        "mcpServerStatus/list",
                        json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
                    );
                    step.replies.push(status);
                }
            }
            (Call::Revert, Some(e)) => {
                self.pending_rollback = None;
                step.events.push(DriverEvent::RollbackFailed(e));
                let line = self.start_turn();
                step.replies.push(line);
                if let Some(thread) = self.thread.clone() {
                    let status = self.request(
                        Call::McpStatus(None),
                        "mcpServerStatus/list",
                        json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
                    );
                    step.replies.push(status);
                }
            }
            (Call::Turn, None) => {
                if let Some(turn) = result.pointer("/turn/id").and_then(Value::as_str) {
                    self.turn = Some(turn.into());
                    self.turn_counted = true;
                    step.events.push(DriverEvent::TurnStarted(Some(turn.into())));
                }
            }
            (Call::McpStatus(req_id), None) => {
                let names = super::connector_sign_in::parse_codex_needs_auth(&result);
                step.events.push(DriverEvent::ConnectorsNeedingSignIn(names));
                if let Some(request_id) = req_id {
                    step.events.push(DriverEvent::ControlReply { request_id, response: Some(result), error: None });
                }
            }
            (Call::McpStatus(req_id), Some(e)) => {
                if let Some(request_id) = req_id {
                    step.events.push(DriverEvent::ControlReply { request_id, response: None, error: Some(e) });
                }
            }
            (Call::McpOAuth(request_id) | Call::McpApp(request_id), error) => {
                let response = error.is_none().then_some(result);
                step.events.push(DriverEvent::ControlReply { request_id, response, error });
            }
            (Call::Initialize | Call::Thread { .. } | Call::Turn, Some(e)) => self.finish(step, true, "error", e, None),
            (Call::Other, _) => {}
        }
    }

    fn notification(&mut self, step: &mut Step, method: &str, p: &Value) {
        let text = |k: &str| p.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        match method {
            "thread/started" => {
                if let Some(id) = p.pointer("/thread/id").and_then(Value::as_str) {
                    self.thread = Some(id.into());
                }
            }
            "turn/plan/updated" => {
                if let Some(steps) = super::tasks::codex(p) {
                    step.events.push(DriverEvent::Tasks(steps));
                }
            }
            "turn/started" => {
                if let Some(id) = p.pointer("/turn/id").and_then(Value::as_str) {
                    self.turn = Some(id.into());
                    self.turn_counted = true;
                    step.events.push(DriverEvent::TurnStarted(Some(id.into())));
                } else if !self.turn_counted {
                    self.turn_counted = true;
                    step.events.push(DriverEvent::TurnStarted(None));
                }
            }
            "item/agentMessage/delta" => {
                let delta = text("delta");
                if !delta.is_empty() {
                    step.event(ClaudeEvent::TextDelta(delta));
                }
            }
            "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
                let delta = text("delta");
                if delta.is_empty() {
                    return;
                }
                let item = text("itemId");
                let starts = !self.reasoning.contains(&item);
                if starts {
                    self.reasoning.push(item);
                }
                step.event(ClaudeEvent::ThinkingDelta { text: delta, starts });
            }
            "item/started" => self.item(step, p.get("item").unwrap_or(&Value::Null), false),
            "item/completed" => self.item(step, p.get("item").unwrap_or(&Value::Null), true),
            "thread/tokenUsage/updated" => {
                let Some(usage) = p.get("tokenUsage") else { return };
                if let Some(w) = number(usage.get("modelContextWindow")) {
                    self.context_window = Some(w as u64);
                }
                self.usage_seen += 1;
                step.event(ClaudeEvent::Usage {
                    message_id: format!("codex-{}", self.usage_seen),
                    tokens: counts(usage.get("last")),
                    model: None,
                });
            }
            "turn/completed" => {
                if !self.turn_counted {
                    self.turn_counted = true;
                    step.events.push(DriverEvent::TurnStarted(None));
                }
                let turn = p.get("turn").cloned().unwrap_or(Value::Null);
                let status = turn.get("status").and_then(Value::as_str).unwrap_or("completed").to_string();
                let error = turn.pointer("/error/message").and_then(Value::as_str).map(str::to_string);
                let failed = status == "failed";
                let duration = number(turn.get("durationMs")).map(|ms| ms / 1000.0);
                let message = error.or_else(|| self.last_error.clone()).filter(|_| failed).unwrap_or_default();
                self.turn = None;
                self.finish(step, failed, &status, message, duration);
            }
            "error" => {
                let message = p.pointer("/error/message").and_then(Value::as_str).unwrap_or("Codex reported an error.").to_string();
                if p.get("willRetry").and_then(Value::as_bool) != Some(true) {
                    self.last_error = Some(message);
                }
            }
            "thread/compacted" => step.event(ClaudeEvent::Notice("compact".into())),
            _ => {}
        }
    }

    fn item(&mut self, step: &mut Step, item: &Value, finished: bool) {
        let (Some(id), Some(kind)) = (item.get("id").and_then(Value::as_str), item.get("type").and_then(Value::as_str)) else { return };
        let id = id.to_string();
        let status = item.get("status").and_then(Value::as_str).unwrap_or(if finished { "completed" } else { "inProgress" });
        let failed = matches!(status, "failed" | "declined");
        match kind {
            "userMessage" if !finished => {
                let text = item
                    .get("content")
                    .and_then(Value::as_array)
                    .map(|parts| parts.iter().filter_map(|p| p.get("text").and_then(Value::as_str)).collect::<Vec<_>>().join("\n"))
                    .unwrap_or_default();
                step.events.push(DriverEvent::UserMessageRead(text));
            }
            "agentMessage" if finished => {
                if let Some(t) = item.get("text").and_then(Value::as_str).filter(|t| !t.is_empty()) {
                    step.event(ClaudeEvent::Text(t.into()));
                }
            }
            "reasoning" if finished => {
                let parts = |k: &str| -> Vec<String> {
                    item.get(k)
                        .and_then(Value::as_array)
                        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
                        .unwrap_or_default()
                };
                let summary = parts("summary");
                let text = if summary.is_empty() { parts("content") } else { summary }.join("\n\n").trim().to_string();
                step.event(ClaudeEvent::Thinking(text));
            }
            "commandExecution" => {
                let command = item.get("command").and_then(Value::as_str).unwrap_or("").to_string();
                if !finished {
                    step.event(ClaudeEvent::ToolUse { id, name: "shell".into(), input: json!({"command": command}), nested: false });
                } else {
                    let exit = number(item.get("exitCode")).unwrap_or(if failed { 1.0 } else { 0.0 });
                    let output = item.get("aggregatedOutput").and_then(Value::as_str).unwrap_or("").to_string();
                    step.event(ClaudeEvent::ToolResult { id, output, is_error: exit != 0.0 || failed });
                }
            }
            "fileChange" => {
                let changes: Vec<(String, String)> = item
                    .get("changes")
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .filter_map(|c| {
                                let path = c.get("path")?.as_str()?.to_string();
                                let kind = match c.pointer("/kind/type").and_then(Value::as_str).unwrap_or("update") {
                                    "add" => "written",
                                    "delete" => "deleted",
                                    _ => "modified",
                                };
                                Some((path, kind.to_string()))
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                let names: Vec<&str> = changes.iter().map(|(p, _)| p.rsplit(['/', '\\']).next().unwrap_or(p)).collect();
                if !finished {
                    step.event(ClaudeEvent::ToolUse {
                        id,
                        name: "apply_patch".into(),
                        input: json!({"description": names.join(", ")}),
                        nested: false,
                    });
                } else {
                    step.event(ClaudeEvent::ToolResult { id, output: String::new(), is_error: failed });
                    if !failed {
                        for (path, kind) in changes {
                            step.events.push(DriverEvent::FileChange { path, kind });
                        }
                    }
                }
            }
            "mcpToolCall" | "dynamicToolCall" => {
                let tool = item.get("tool").and_then(Value::as_str).unwrap_or("tool");
                let name = match item.get("server").and_then(Value::as_str) {
                    Some(server) => format!("mcp__{server}__{tool}"),
                    None => tool.to_string(),
                };
                if !finished {
                    let input = item.get("arguments").cloned().filter(Value::is_object).unwrap_or_else(|| json!({}));
                    step.event(ClaudeEvent::ToolUse { id, name, input, nested: false });
                } else if status != "inProgress" {
                    let failed = failed || item.get("success").and_then(Value::as_bool) == Some(false);
                    let output = item
                        .pointer("/error/message")
                        .and_then(Value::as_str)
                        .map(str::to_string)
                        .unwrap_or_else(|| super::parsers::result_text(item.pointer("/result/content")));
                    step.event(ClaudeEvent::ToolResult { id: id.clone(), output, is_error: failed });
                    // A finished MCP tool call with an app (`ui://` page): Nook fetches and saves its HTML.
                    if kind == "mcpToolCall" && status == "completed" && item.get("error").is_none_or(Value::is_null) {
                        if let (Some(result), Some(uri), Some(server), Some(tool_name)) = (
                            item.get("result").filter(|v| !v.is_null()),
                            super::mcp_apps::resource_uri_from_codex_item(item),
                            item.get("server").and_then(Value::as_str),
                            item.get("tool").and_then(Value::as_str),
                        ) {
                            step.events.push(DriverEvent::McpApp {
                                call_id: id,
                                server: server.to_string(),
                                tool: tool_name.to_string(),
                                arguments: item.get("arguments").filter(|v| !v.is_null()).and_then(|v| serde_json::to_string(v).ok()),
                                result: serde_json::to_string(result).ok(),
                                resource_uri: uri,
                            });
                        }
                    }
                }
            }
            "webSearch" => {
                if !finished {
                    let query = item.get("query").and_then(Value::as_str).unwrap_or("");
                    step.event(ClaudeEvent::ToolUse { id, name: "web_search".into(), input: json!({"query": query}), nested: false });
                } else {
                    step.event(ClaudeEvent::ToolResult { id, output: String::new(), is_error: false });
                }
            }
            "contextCompaction" if !finished => step.event(ClaudeEvent::CompactionStarted),
            "contextCompaction" if finished && failed => step.event(ClaudeEvent::CompactionFailed(None)),
            "contextCompaction" if finished => step.event(ClaudeEvent::Notice("compact".into())),
            _ => {}
        }
    }

    fn server_request(&mut self, step: &mut Step, id: RpcId, method: &str, p: &Value) {
        let text = |k: &str| p.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        let key = format!("codex-{}", id.text());
        let (kind, tool, input) = match method {
            "item/commandExecution/requestApproval" => (
                ApprovalKind::Command,
                "shell".to_string(),
                json!({"command": text("command"), "cwd": text("cwd"), "reason": text("reason")}),
            ),
            "execCommandApproval" => {
                let command = super::models::tool_summary::command(&json!({"command": p.get("command")})).unwrap_or_default();
                (
                    ApprovalKind::LegacyCommand,
                    "shell".to_string(),
                    json!({"command": command, "cwd": text("cwd"), "reason": text("reason")}),
                )
            }
            "item/fileChange/requestApproval" | "applyPatchApproval" => {
                let kind = if method == "applyPatchApproval" { ApprovalKind::LegacyPatch } else { ApprovalKind::FileChange };
                let reason = text("reason");
                let description =
                    if reason.is_empty() { tr("Bestandswijzigingen toepassen", "Apply file changes").to_string() } else { reason };
                (kind, "apply_patch".to_string(), json!({"description": description, "path": text("grantRoot")}))
            }
            "mcpServer/elicitation/request" => {
                let fields = p.pointer("/requestedSchema/properties").and_then(Value::as_object).is_some_and(|f| !f.is_empty());
                let form = p.get("mode").and_then(Value::as_str).is_some_and(|m| ["form", "openai/form", "openaiForm"].contains(&m));
                if fields || !form {
                    // A form to fill in (or a page to open) is not something Allow or Deny answers: declined, so nothing waits.
                    step.replies.push(WIRE.response(&id, json!({"action": "decline"})));
                    return;
                }
                let server = text("serverName");
                let tool = p.pointer("/_meta/tool_name").and_then(Value::as_str).unwrap_or("confirm");
                (ApprovalKind::McpTool, format!("mcp__{server}__{tool}"), json!({"description": text("message")}))
            }
            "item/tool/requestUserInput" => {
                let mut ids = vec![];
                let questions: Vec<Value> = p
                    .get("questions")
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .filter_map(|q| {
                                let qid = q.get("id")?.as_str()?;
                                let question = q.get("question")?.as_str()?;
                                ids.push((question.to_string(), qid.to_string()));
                                Some(json!({
                                    "question": question,
                                    "header": q.get("header").and_then(Value::as_str).unwrap_or(""),
                                    "options": q.get("options").cloned().unwrap_or_else(|| json!([])),
                                    "multiSelect": false,
                                }))
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                if questions.is_empty() {
                    step.replies.push(WIRE.error(&id, -32602, "No questions."));
                    return;
                }
                self.questions.insert(key.clone(), Question { rpc: id, ids });
                step.event(ClaudeEvent::PermissionRequest {
                    request_id: key,
                    tool: "AskUserQuestion".into(),
                    input: json!({"questions": questions}),
                    suggestions: None,
                    tool_use_id: None,
                });
                return;
            }
            _ => {
                step.replies.push(WIRE.error(&id, -32601, "Nook does not handle this request."));
                return;
            }
        };
        self.approvals.insert(key.clone(), (id, kind));
        // Codex remembers an approval for the rest of the session: that is the "Always" Nook offers.
        let always = kind != ApprovalKind::McpTool || p.pointer("/_meta/persist").is_some();
        step.event(ClaudeEvent::PermissionRequest {
            request_id: key,
            tool,
            input,
            suggestions: always.then(|| json!([{"type": "session"}])),
            tool_use_id: None,
        });
    }
}

/// Codex counts cached input inside `inputTokens`; Nook keeps them apart, as for the other agents.
pub fn counts(raw: Option<&Value>) -> TokenCounts {
    let raw = raw.cloned().unwrap_or(Value::Null);
    let n = |k: &str| number(raw.get(k)).unwrap_or(0.0).max(0.0) as u64;
    let cached = n("cachedInputTokens");
    TokenCounts {
        input: n("inputTokens").saturating_sub(cached),
        output: n("outputTokens"),
        cache_read: cached,
        cache_write: n("cacheWriteInputTokens"),
        cache_ttl: None,
    }
}

impl Driver for CodexDriver {
    fn receive(&mut self, line: &str) -> Step {
        let mut step = Step::default();
        match driver::parse(line) {
            Some(Message::Response { id, result, error }) => {
                let call = self.calls.remove(&id).unwrap_or(Call::Other);
                self.response(&mut step, call, result, error);
            }
            Some(Message::Notification { method, params }) => self.notification(&mut step, &method, &params),
            Some(Message::Request { id, method, params }) => self.server_request(&mut step, id, &method, &params),
            None => {}
        }
        step
    }

    fn decide(&mut self, request_id: &str, allow: bool, always: bool) -> Vec<String> {
        let Some((id, kind)) = self.approvals.remove(request_id) else { return vec![] };
        let answer = match kind {
            ApprovalKind::Command | ApprovalKind::FileChange => {
                json!({"decision": if !allow { "decline" } else if always { "acceptForSession" } else { "accept" }})
            }
            ApprovalKind::LegacyCommand | ApprovalKind::LegacyPatch => {
                json!({"decision": if !allow { "denied" } else if always { "approved_for_session" } else { "approved" }})
            }
            ApprovalKind::McpTool if !allow => json!({"action": "decline"}),
            ApprovalKind::McpTool => {
                let mut a = json!({"action": "accept", "content": {}});
                if always {
                    a["_meta"] = json!({"persist": "session"});
                }
                a
            }
        };
        vec![WIRE.response(&id, answer)]
    }

    fn answer(&mut self, request_id: &str, answers: &[(String, Vec<String>)]) -> Option<Vec<String>> {
        let q = self.questions.remove(request_id)?;
        let mut filled = serde_json::Map::new();
        for (question, chosen) in answers {
            if let Some((_, qid)) = q.ids.iter().find(|(text, _)| text == question) {
                filled.insert(qid.clone(), json!({"answers": chosen}));
            }
        }
        Some(vec![WIRE.response(&q.rpc, json!({"answers": filled}))])
    }

    fn steer(&mut self, text: &str) -> Option<Vec<String>> {
        let (thread, turn) = (self.thread.clone()?, self.turn.clone()?);
        if self.finished {
            return None;
        }
        Some(vec![self.request(
            Call::Other,
            "turn/steer",
            json!({"threadId": thread, "expectedTurnId": turn, "input": [{"type": "text", "text": text}]}),
        )])
    }

    fn interrupt(&mut self) -> Vec<String> {
        let mut lines: Vec<String> = self
            .approvals
            .drain()
            .map(|(_, (id, kind))| {
                let answer = match kind {
                    ApprovalKind::McpTool => json!({"action": "cancel"}),
                    ApprovalKind::LegacyCommand | ApprovalKind::LegacyPatch => json!({"decision": "abort"}),
                    ApprovalKind::Command | ApprovalKind::FileChange => json!({"decision": "cancel"}),
                };
                WIRE.response(&id, answer)
            })
            .collect();
        if let (Some(thread), Some(turn)) = (self.thread.clone(), self.turn.clone()) {
            lines.push(self.request(Call::Other, "turn/interrupt", json!({"threadId": thread, "turnId": turn})));
        }
        lines
    }

    fn sign_in_connector(&mut self, request_id: &str, server: &str) -> Option<Vec<String>> {
        if self.finished {
            return None;
        }
        Some(vec![self.request(Call::McpOAuth(request_id.into()), "mcpServer/oauth/login", json!({"name": server}))])
    }

    fn check_connectors(&mut self, request_id: &str) -> Option<Vec<String>> {
        let thread = self.thread.clone()?;
        if self.finished {
            return None;
        }
        Some(vec![self.request(
            Call::McpStatus(Some(request_id.into())),
            "mcpServerStatus/list",
            json!({"threadId": thread, "detail": "toolsAndAuthOnly"}),
        )])
    }

    fn reconnect_connectors(&mut self, _servers: &[String]) -> Option<Vec<String>> {
        if self.finished {
            return None;
        }
        Some(vec![self.request(Call::Other, "config/mcpServer/reload", json!({}))])
    }

    fn mcp_app_request(&mut self, request_id: &str, method: &str, mut params: Value) -> Option<Vec<String>> {
        let thread = self.thread.clone()?;
        if self.finished {
            return None;
        }
        if let Some(obj) = params.as_object_mut() {
            obj.entry("threadId".to_string()).or_insert_with(|| json!(thread));
        }
        Some(vec![self.request(Call::McpApp(request_id.into()), method, params)])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::workspace::models::RunProvider;
    use std::collections::BTreeMap;

    fn input(resume: Option<&str>) -> CommandInput {
        CommandInput {
            provider: RunProvider::Codex,
            executable: "/usr/bin/codex".into(),
            prompt: "Fix the test".into(),
            model: "gpt-5-codex".into(),
            mode: ExecutionMode::Agent,
            permission: PermissionPolicy::AcceptEdits,
            instructions: "Use tabs".into(),
            working_directory: "/w".into(),
            additional_directories: vec![],
            resume_session_id: resume.map(str::to_string),
            fork_session: false,
            resume_at: None,
            pending_rollback: None,
            account_environment: BTreeMap::new(),
            run_id: "run-1".into(),
            profile_id: "default".into(),
            bridge: None,
            effort: Some("high".into()),
            tool_search: None,
            tuning: Default::default(),
            omit_agent_credits: false,
            custom_agent: None,
            mcp_app_contexts: vec![],
        }
    }

    #[test]
    fn rollback_runs_before_turn_and_falls_back_to_revert() {
        let mut i = input(Some("th-1"));
        i.pending_rollback = Some(super::super::rollback::PendingRollback {
            thread_id: Some("th-1".into()),
            num_turns: 2,
            before_turn_id: Some("t-2".into()),
            ..Default::default()
        });
        let (_spec, mut d) = launch(&i);
        let _ = d.receive(r#"{"id":1,"result":{}}"#);
        let s = d.receive(r#"{"id":2,"result":{"thread":{"id":"th-1"}}}"#);
        let rb = sent(&s.replies[0]);
        assert_eq!(rb["method"], "thread/rollback");
        assert_eq!(rb["params"]["threadId"], "th-1");
        assert_eq!(rb["params"]["numTurns"], 2);
        // Unsupported method falls back to thread/revert.
        let s = d.receive(r#"{"id":3,"error":{"code":-32601,"message":"Method not found"}}"#);
        let rev = sent(&s.replies[0]);
        assert_eq!(rev["method"], "thread/revert");
        assert_eq!(rev["params"]["threadId"], "th-1");
        assert_eq!(rev["params"]["beforeTurnId"], "t-2");
        // Succeeding revert emits RollbackApplied and starts the turn.
        let s = d.receive(r#"{"id":4,"result":{}}"#);
        assert!(s.events.iter().any(|e| matches!(e, DriverEvent::RollbackApplied)));
        assert_eq!(sent(&s.replies[0])["method"], "turn/start");
    }

    fn sent(line: &str) -> Value {
        serde_json::from_str(line.trim()).unwrap()
    }

    fn claude(step: &Step) -> Vec<ClaudeEvent> {
        step.events.iter().filter_map(|e| if let DriverEvent::Claude(c) = e { Some(c.clone()) } else { None }).collect()
    }

    #[test]
    fn handshake_turn_and_approvals() {
        let (spec, mut d) = launch(&input(Some("th-1")));
        assert_eq!(spec.arguments, vec!["app-server"]);
        assert!(spec.keeps_input_open);
        assert_eq!(sent(&spec.initial_input[0])["method"], "initialize");
        let s = d.receive(r#"{"id":1,"result":{}}"#);
        assert_eq!(sent(&s.replies[0])["method"], "initialized");
        let resume = sent(&s.replies[1]);
        assert_eq!(resume["method"], "thread/resume");
        assert_eq!(resume["params"]["threadId"], "th-1");
        assert_eq!(resume["params"]["developerInstructions"], "Use tabs");
        let s = d.receive(r#"{"id":2,"result":{"thread":{"id":"th-1"},"model":"gpt-5-codex"}}"#);
        assert_eq!(claude(&s)[0], ClaudeEvent::Initialized { session_id: "th-1".into(), model: Some("gpt-5-codex".into()) });
        let turn = sent(&s.replies[0]);
        assert_eq!(turn["method"], "turn/start");
        assert_eq!(turn["params"]["approvalPolicy"], "on-request");
        assert_eq!(turn["params"]["sandboxPolicy"]["type"], "workspaceWrite");
        assert_eq!(turn["params"]["effort"], "high");
        d.receive(r#"{"method":"turn/started","params":{"turn":{"id":"t-1"}}}"#);
        let steer = d.steer("also docs").unwrap();
        assert_eq!(sent(&steer[0])["params"]["expectedTurnId"], "t-1");
        let s = d.receive(
            r#"{"id":"r9","method":"item/commandExecution/requestApproval","params":{"itemId":"c1","command":"rm -rf build","cwd":"/w"}}"#,
        );
        match &claude(&s)[0] {
            ClaudeEvent::PermissionRequest { request_id, tool, input, suggestions, .. } => {
                assert_eq!((request_id.as_str(), tool.as_str()), ("codex-r9", "shell"));
                assert_eq!(input["command"], "rm -rf build");
                assert!(suggestions.is_some());
            }
            other => panic!("{other:?}"),
        }
        let answer = sent(&d.decide("codex-r9", true, true)[0]);
        assert_eq!((answer["id"].clone(), answer["result"]["decision"].clone()), (json!("r9"), json!("acceptForSession")));
        assert!(d.decide("codex-r9", true, false).is_empty(), "answered once");
        let s = d.receive(r#"{"method":"item/completed","params":{"item":{"id":"f1","type":"fileChange","status":"completed","changes":[{"path":"/w/a.rs","kind":{"type":"update"}},{"path":"/w/b.rs","kind":{"type":"add"}}]}}}"#);
        assert!(s.events.contains(&DriverEvent::FileChange { path: "/w/b.rs".into(), kind: "written".into() }));
        d.receive(r#"{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"inputTokens":100,"cachedInputTokens":40,"outputTokens":7},"modelContextWindow":272000}}}"#);
        let s = d.receive(r#"{"method":"turn/completed","params":{"turn":{"id":"t-1","status":"completed","durationMs":1500}}}"#);
        match &claude(&s)[0] {
            ClaudeEvent::Result(r) => {
                assert!(!r.is_error);
                assert_eq!(r.session_id.as_deref(), Some("th-1"));
                assert_eq!(r.usage.context_window, Some(272_000));
                assert_eq!(r.usage.duration_seconds, Some(1.5));
            }
            other => panic!("{other:?}"),
        }
        assert_eq!(counts(Some(&json!({"inputTokens": 100, "cachedInputTokens": 40}))).input, 60);
    }

    #[test]
    fn gone_thread_starts_anew_and_questions() {
        let (_, mut d) = launch(&input(Some("old")));
        d.receive(r#"{"id":1,"result":{}}"#);
        let s = d.receive(r#"{"id":2,"error":{"code":-32600,"message":"no rollout found for thread id old"}}"#);
        assert!(matches!(&s.events[0], DriverEvent::System(_)));
        assert_eq!(sent(&s.replies[0])["method"], "thread/start");
        let s = d.receive(r#"{"id":5,"method":"item/tool/requestUserInput","params":{"questions":[{"id":"q1","question":"Which?","options":[{"label":"A","description":""}]}]}}"#);
        assert!(matches!(&claude(&s)[0], ClaudeEvent::PermissionRequest { tool, .. } if tool == "AskUserQuestion"));
        let reply = sent(&d.answer("codex-5", &[("Which?".into(), vec!["A".into()])]).unwrap()[0]);
        assert_eq!(reply["result"]["answers"]["q1"]["answers"][0], "A");
        let (approval, sandbox) = policy(ExecutionMode::Plan, PermissionPolicy::Bypass);
        assert_eq!((approval, sandbox["type"].as_str()), ("untrusted", Some("readOnly")));
        assert_eq!(policy(ExecutionMode::Agent, PermissionPolicy::Bypass).0, "never");
    }

    #[test]
    fn says_when_it_took_in_a_message() {
        let mut d = CodexDriver::new(&input(None));
        let s = d.receive(r#"{"method":"item/started","params":{"item":{"id":"u1","type":"userMessage","content":[{"type":"text","text":"also fix b"}]}}}"#);
        assert_eq!(s.events, vec![DriverEvent::UserMessageRead("also fix b".into())]);
    }

    #[test]
    fn connector_sign_in_status_oauth_and_reload() {
        let (_, mut d) = launch(&input(None));
        d.receive(r#"{"id":1,"result":{}}"#);
        let s = d.receive(r#"{"id":2,"result":{"thread":{"id":"th-9"}}}"#);
        assert_eq!(sent(&s.replies[0])["method"], "turn/start");
        let status_req = sent(&s.replies[1]);
        assert_eq!(status_req["method"], "mcpServerStatus/list");
        assert_eq!(status_req["params"]["threadId"], "th-9");
        let status_id = status_req["id"].as_i64().unwrap();
        let s = d.receive(&format!(
            r#"{{"id":{status_id},"result":{{"data":[{{"name":"Linear","authStatus":"notLoggedIn"}},{{"name":"nook","authStatus":"unsupported"}}]}}}}"#
        ));
        assert_eq!(s.events, vec![DriverEvent::ConnectorsNeedingSignIn(vec!["Linear".into()])]);

        let login = d.sign_in_connector("req-1", "Linear").unwrap();
        let login_req = sent(&login[0]);
        assert_eq!(login_req["method"], "mcpServer/oauth/login");
        assert_eq!(login_req["params"]["name"], "Linear");
        let login_id = login_req["id"].as_i64().unwrap();
        let s = d.receive(&format!(r#"{{"id":{login_id},"result":{{"authorizationUrl":"https://linear.app/oauth"}}}}"#));
        assert_eq!(
            s.events,
            vec![DriverEvent::ControlReply {
                request_id: "req-1".into(),
                response: Some(json!({"authorizationUrl": "https://linear.app/oauth"})),
                error: None,
            }]
        );

        let reload = d.reconnect_connectors(&["Linear".into()]).unwrap();
        assert_eq!(sent(&reload[0])["method"], "config/mcpServer/reload");
    }

    #[test]
    fn accept_edits_sandbox_policy_includes_additional_writable_roots() {
        let base = std::env::temp_dir().join(format!("nook-codex-roots-{}", uuid::Uuid::new_v4()));
        let primary = base.join("app");
        let extra = base.join("api");
        std::fs::create_dir_all(&primary).unwrap();
        std::fs::create_dir_all(&extra).unwrap();
        let p_str = primary.to_string_lossy().into_owned();
        let e_str = extra.to_string_lossy().into_owned();

        let p = policy_with_roots(ExecutionMode::Agent, PermissionPolicy::AcceptEdits, Some(&p_str), &[e_str]);
        assert_eq!(p.1["type"], "workspaceWrite");
        let roots = p.1["writableRoots"].as_array().expect("writableRoots present");
        assert_eq!(roots.len(), 2);

        let ask = policy_with_roots(ExecutionMode::Agent, PermissionPolicy::Ask, Some(&p_str), &["/work/api".into()]);
        assert_eq!(ask.1["type"], "readOnly");

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn mcp_app_events_context_and_requests() {
        let mut inp = input(None);
        inp.mcp_app_contexts = vec![("mcp_app_abcd1234".into(), "Selected row 2".into())];
        let (_, mut d) = launch(&inp);
        d.receive(r#"{"id":1,"result":{}}"#);
        let s = d.receive(r#"{"id":2,"result":{"thread":{"id":"th-7"}}}"#);
        let turn = sent(&s.replies[0]);
        assert_eq!(turn["params"]["additionalContext"]["mcp_app_abcd1234"]["kind"], "untrusted");
        assert_eq!(turn["params"]["additionalContext"]["mcp_app_abcd1234"]["value"], "Selected row 2");

        let s = d.receive(
            r#"{"method":"item/completed","params":{"item":{"id":"m1","type":"mcpToolCall","status":"completed","server":"charts","tool":"plot","arguments":{"x":1},"result":{"content":[{"type":"text","text":"Plotted"}]},"mcpAppUi":{"resourceUri":"ui://chart/1"}}}}"#,
        );
        assert!(s.events.iter().any(|e| matches!(
            e,
            DriverEvent::McpApp { call_id, server, tool, resource_uri, .. }
            if call_id == "m1" && server == "charts" && tool == "plot" && resource_uri == "ui://chart/1"
        )));

        let req = d.mcp_app_request("app-1", "mcpServer/resource/read", json!({"server": "charts", "uri": "ui://chart/1"})).unwrap();
        let parsed = sent(&req[0]);
        assert_eq!(parsed["method"], "mcpServer/resource/read");
        assert_eq!(parsed["params"]["threadId"], "th-7");
        let id = parsed["id"].as_i64().unwrap();
        let reply = d.receive(&format!(r#"{{"id":{id},"result":{{"contents":[]}}}}"#));
        assert_eq!(
            reply.events,
            vec![DriverEvent::ControlReply { request_id: "app-1".into(), response: Some(json!({"contents": []})), error: None }]
        );
    }
}
