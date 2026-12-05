//! The bridge's tools for an agent's pull request beyond creating, watching and reading one (AG-150,
//! `WorkspaceBridge+PullRequestActions` on the Mac): `pull_request_ci_logs`, `pull_request_rerun_checks`,
//! `pull_request_update`, and the labels `pull_request_create` adds. The rules are in
//! `nook_core::workspace::bridge_pr_actions`; the GitHub calls in `nook_core::connectors::pull_actions`.
//!
//! GitHub only for now: the desktop app's other forges (GitLab, Gitea, Bitbucket, Azure DevOps) have no CI log, re-run or
//! label calls here yet, so these tools say so instead of guessing (see docs/WINDOWS-PARITY.md, AG-150).

use nook_core::connectors::pulls::{self, CheckOutcome};
use nook_core::connectors::{actions, hub::Env, pull_actions};
use nook_core::i18n::trf;
use nook_core::workspace::bridge::{parse_pr_target, parse_pr_url, BridgeCaller, BridgeTool, PrHost, PullRequestRef, ToolResult, Verdict};
use nook_core::workspace::bridge_pr_actions::{self as rules, FailedJob, UpdateAction};
use serde_json::{Map, Value};
use tauri::{AppHandle, Manager};

use super::{audit, check, enabled, refusal, workspace, Context};
use crate::connectors::Connectors;

fn env(app: &AppHandle) -> Result<std::sync::Arc<Env>, String> {
    Ok(app.try_state::<Connectors>().ok_or("Connectors are not ready.")?.env.clone())
}

/// The pull request a call is about, on GitHub, with the tokens to try.
async fn github_target(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<(PullRequestRef, Vec<String>), String> {
    let reference = super::pulls::resolve_target(app, parse_pr_target(a)?, caller).await?;
    if !matches!(reference.host, PrHost::Github) {
        return Err(format!(
            "Nook on this computer reads CI logs and changes pull requests on GitHub only; {} is not supported for this yet. Use get_pull_request_status, or ask the user to do it on the forge.",
            reference.url
        ));
    }
    let tokens = crate::workspace::github_tokens(app, &reference.repo);
    if tokens.is_empty() {
        return Err("No GitHub account is connected in Nook (Settings › Accounts & connections).".into());
    }
    Ok((reference, tokens))
}

/// The pull request read with the first token that may, and that token.
async fn load_detail(env: &Env, tokens: &[String], reference: &PullRequestRef) -> Result<(pulls::PullRequestDetail, String), String> {
    let mut last = None;
    for token in tokens {
        match pulls::load_detail(env, token, &reference.repo, reference.number).await {
            Ok(detail) => return Ok((detail, token.clone())),
            Err(e) => last = Some(e.message),
        }
    }
    Err(last.unwrap_or_else(|| format!("Could not read {}#{}.", reference.repo, reference.number)))
}

async fn load_facts(env: &Env, tokens: &[String], reference: &PullRequestRef) -> Result<(rules::PullFacts, String), String> {
    let mut last = None;
    for token in tokens {
        match pull_actions::load_facts(env, token, &reference.repo, reference.number).await {
            Ok(facts) => return Ok((facts, token.clone())),
            Err(e) => last = Some(e.message),
        }
    }
    Err(last.unwrap_or_else(|| format!("Could not read {}#{}.", reference.repo, reference.number)))
}

/// The branch the caller's folder is on.
async fn caller_branch(app: &AppHandle, caller: &BridgeCaller) -> Option<String> {
    let manager = workspace(app)?.manager.clone();
    let dir = caller.directory.clone();
    tauri::async_runtime::spawn_blocking(move || manager.git()?.current_branch(&dir)).await.ok().flatten()
}

// MARK: CI logs

pub(super) async fn pull_request_ci_logs(app: &AppHandle, a: &Map<String, Value>, caller: &BridgeCaller) -> Result<ToolResult, String> {
    if let Verdict::Refuse(reason) = check(app, BridgeTool::PullRequestCiLogs, caller, None) {
        return Err(refusal(reason).into());
    }
    let (reference, tokens) = github_target(app, a, caller).await?;
    let env = env(app)?;
    let (detail, token) = load_detail(&env, &tokens, &reference).await?;
    let url = detail.url.clone().unwrap_or_else(|| reference.url.clone());
    let only = a.get("check").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let failing = rules::failing(&detail.checks, only);
    if failing.is_empty() {
        let pending = detail.checks.iter().any(|c| c.outcome == CheckOutcome::Pending);
        let named = only.map(|o| format!(" named like \"{o}\"")).unwrap_or_default();
        return Ok(ToolResult::text(format!("No failed checks{named} on {url}{}", if pending { "; some still run." } else { "." })));
    }
    let mut jobs = Vec::new();
    for check in failing.iter().take(rules::MAX_JOBS) {
        let mut job = FailedJob { name: check.name.clone(), url: check.url.clone(), ..Default::default() };
        match check.url.as_deref().and_then(pulls::job_id) {
            Some(id) => match pulls::load_ci_log(&env, &token, &detail.repo, id).await {
                Ok(log) => {
                    let steps: Vec<String> =
                        log.steps.iter().filter(|s| s.outcome == CheckOutcome::Failing).map(|s| s.name.clone()).collect();
                    if !steps.is_empty() {
                        job.note = format!("Failed step: {}.", steps.join(", "));
                    }
                    match log.text {
                        Some(text) if !text.trim().is_empty() => job.log = rules::excerpt(&text, log.omitted_lines, rules::PER_JOB),
                        _ => job.note = format!("{} GitHub has no log for this job yet.", job.note).trim().to_string(),
                    }
                }
                Err(e) => job.note = e.message,
            },
            None => {
                job.note = format!(
                    "Not a GitHub Actions job, so Nook cannot read its log.{}",
                    if check.detail.is_empty() { String::new() } else { format!(" It says: {}", check.detail) }
                )
            }
        }
        jobs.push(job);
    }
    Ok(ToolResult::text(rules::render(&jobs, &url, failing.len(), rules::TOTAL)))
}

// MARK: Re-running failed checks

pub(super) async fn pull_request_rerun_checks(
    app: &AppHandle,
    a: &Map<String, Value>,
    caller: &BridgeCaller,
    context: &Context,
) -> Result<ToolResult, String> {
    let tool = BridgeTool::PullRequestRerunChecks;
    if let Verdict::Refuse(reason) = check(app, tool, caller, None) {
        return Err(refusal(reason).into());
    }
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let (reference, tokens) = github_target(app, a, caller).await?;
    let env = env(app)?;
    let (detail, _) = load_detail(&env, &tokens, &reference).await?;
    let target = format!("{}#{}", detail.repo, detail.number);
    let failing = rules::failing(&detail.checks, None);
    if failing.is_empty() {
        return Ok(ToolResult::text(format!("{target} has no failed checks to run again.")));
    }
    let runs = rules::github_runs(&detail.checks);
    if runs.is_empty() {
        let names: Vec<&str> = failing.iter().map(|c| c.name.as_str()).collect();
        return Err(format!(
            "The failed checks of {target} are not GitHub Actions runs, so Nook cannot run them again: {}.",
            names.join(", ")
        ));
    }
    let (facts, _) = load_facts(&env, &tokens, &reference).await?;
    let own = rules::is_own(&facts.head_branch, facts.head_is_fork, caller_branch(app, caller).await.as_deref());
    match rules::verdict(tool, caller, own, false, enabled(app)) {
        Verdict::Refuse(reason) => return Err(refusal(reason).into()),
        Verdict::Ask(reason) => {
            let list: Vec<String> = failing.iter().map(|c| format!("- {}", c.name)).collect();
            let title: String =
                trf("{agent} wil mislukte checks opnieuw draaien", "{agent} wants to re-run failed checks", &[("agent", &caller.agent)]);
            let allowed = ws
                .bridge
                .ask(
                    app,
                    caller,
                    tool,
                    title,
                    format!("{target} · **{}**\n\n{}", detail.title, list.join("\n")),
                    reference.url.clone(),
                    &context.connection,
                )
                .await;
            if !allowed {
                audit(app, tool, caller, &target, "niet toegestaan");
                return Err(refusal(reason).into());
            }
        }
        Verdict::Allow => {}
    }
    let pairs: Vec<(String, String)> = tokens.iter().map(|t| (String::new(), t.clone())).collect();
    for run in &runs {
        if let Err(e) = actions::run_action(&env, &pairs, &detail.repo, *run, "rerunFailed").await {
            audit(app, tool, caller, &target, &format!("error: {}", e.message));
            return Err(e.message);
        }
    }
    audit(app, tool, caller, &target, &format!("{} restarted", runs.len()));
    Ok(ToolResult::text(format!(
        "Started {} failed workflow run(s) of {target} again. Use watch_pull_request to hear how they end.",
        runs.len()
    )))
}

// MARK: Changing a pull request

pub(super) async fn pull_request_update(
    app: &AppHandle,
    a: &Map<String, Value>,
    caller: &BridgeCaller,
    context: &Context,
) -> Result<ToolResult, String> {
    let tool = BridgeTool::PullRequestUpdate;
    let action = UpdateAction::parse(a)?;
    if let Verdict::Refuse(reason) = rules::verdict(tool, caller, false, action.is_destructive(), enabled(app)) {
        return Err(refusal(reason).into());
    }
    let ws = workspace(app).ok_or("Nook is not ready.")?;
    let (reference, tokens) = github_target(app, a, caller).await?;
    let env = env(app)?;
    let (facts, token) = load_facts(&env, &tokens, &reference).await?;
    let target = format!("{}#{}", facts.repo, facts.number);
    let summary = action.summary();
    let changes = rules::forge_actions(&action, &facts)?;
    if !matches!(action, UpdateAction::Merge(_)) && changes.is_empty() {
        return Ok(ToolResult::text(format!("Nothing to change on {target}: {summary} is already so.")));
    }
    let own = rules::is_own(&facts.head_branch, facts.head_is_fork, caller_branch(app, caller).await.as_deref());
    match rules::verdict(tool, caller, own, action.is_destructive(), enabled(app)) {
        Verdict::Refuse(reason) => return Err(refusal(reason).into()),
        Verdict::Ask(reason) => {
            let title: String =
                trf("{agent} wil een pull request aanpassen", "{agent} wants to change a pull request", &[("agent", &caller.agent)]);
            let allowed = ws
                .bridge
                .ask(
                    app,
                    caller,
                    tool,
                    title,
                    format!("{target} · `{}` → `{}`\n\n**{}**\n\n{summary}", facts.head_branch, facts.base_branch, facts.title),
                    reference.url.clone(),
                    &context.connection,
                )
                .await;
            if !allowed {
                audit(app, tool, caller, &format!("{target} {summary}"), "niet toegestaan");
                return Err(refusal(reason).into());
            }
        }
        Verdict::Allow => {}
    }
    if let UpdateAction::Merge(method) = &action {
        let method = match method {
            Some(m) => m.clone(),
            None => match pulls::allowed_methods(&env, &token, &facts.repo, facts.number).await {
                Some(allowed) if !allowed.iter().any(|m| m == "merge") && !allowed.is_empty() => allowed[0].clone(),
                _ => "merge".to_string(),
            },
        };
        // Only the head the user approved: GitHub refuses when someone pushed in the meantime.
        return match pulls::merge_pull(&env, &token, &facts.repo, facts.number, &method, Some(&facts.head_sha)).await {
            Ok(_) => {
                audit(app, tool, caller, &format!("{target} {summary}"), &format!("merged ({method})"));
                Ok(ToolResult::text(format!("Merged {target} ({method}).")))
            }
            Err(e) => {
                audit(app, tool, caller, &format!("{target} {summary}"), &format!("error: {}", e.message));
                Err(e.message)
            }
        };
    }
    for change in &changes {
        if let Err(e) = pull_actions::perform(&env, &token, &facts, change).await {
            audit(app, tool, caller, &format!("{target} {summary}"), &format!("error: {}", e.message));
            return Err(e.message);
        }
    }
    audit(app, tool, caller, &format!("{target} {summary}"), "ok");
    Ok(ToolResult::text(format!("Done on {target}: {summary}.")))
}

/// The labels `pull_request_create` was given, added once the pull request exists on GitHub; approved with it. Returns a
/// sentence for the answer, empty without labels.
pub(super) async fn add_labels(app: &AppHandle, labels: &[String], link: &str, caller: &BridgeCaller) -> String {
    if labels.is_empty() {
        return String::new();
    }
    let result: Result<(), String> = async {
        let reference = parse_pr_url(link).filter(|r| matches!(r.host, PrHost::Github)).ok_or("Nook sets labels on GitHub only.")?;
        let tokens = crate::workspace::github_tokens(app, &reference.repo);
        let env = env(app)?;
        let (facts, token) = load_facts(&env, &tokens, &reference).await?;
        for change in rules::forge_actions(&UpdateAction::AddLabels(labels.to_vec()), &facts)? {
            pull_actions::perform(&env, &token, &facts, &change).await.map_err(|e| e.message)?;
        }
        Ok(())
    }
    .await;
    match result {
        Ok(()) => format!(" Labels: {}.", labels.join(", ")),
        Err(e) => {
            audit(app, BridgeTool::PullRequestCreate, caller, link, &format!("labels: {e}"));
            format!(" The labels were not set ({e}); try pull_request_update.")
        }
    }
}
