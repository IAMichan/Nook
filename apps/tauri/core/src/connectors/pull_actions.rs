//! GitHub calls for the bridge's pull request tools (AG-150, `bridge_pr_actions`): reading what an update needs (state,
//! labels, head, node id), and the changes themselves (labels, draft and ready, reviewers, close). Merging goes through
//! `pulls::merge_pull`, re-running failed CI through `actions::run_action`, CI logs through `pulls::load_ci_log`.

use serde_json::{json, Value};

use super::github::{api, headers};
use super::hub::Env;
use super::{CResult, ConnectorError, ErrorKind};
use crate::workspace::bridge_pr_actions::{ForgeAction, PullFacts};

/// The error GitHub gave in its own words when it gave some.
fn refused(status: u16, bytes: &[u8]) -> ConnectorError {
    let message =
        serde_json::from_slice::<Value>(bytes).ok().and_then(|v| v["message"].as_str().map(str::to_string)).filter(|m| !m.is_empty());
    match message {
        Some(m) => ConnectorError::kind(format!("GitHub: {m} ({status})"), ErrorKind::for_http(status)),
        None => super::status_error(status, "GitHub"),
    }
}

async fn call(env: &Env, token: &str, method: &str, path: &str, body: Option<Value>) -> CResult<Value> {
    let url = format!("{}{path}", api());
    let (status, bytes) = env.http.send(method, &url, &headers(token), body.as_ref(), "GitHub").await?;
    if !(200..300).contains(&status) {
        return Err(refused(status, &bytes));
    }
    Ok(serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

/// The pull request as `pull_request_update` reads it.
pub async fn load_facts(env: &Env, token: &str, repo: &str, number: i64) -> CResult<PullFacts> {
    let pull = call(env, token, "GET", &format!("/repos/{repo}/pulls/{number}"), None).await?;
    PullFacts::parse(&pull).ok_or_else(|| ConnectorError::new("GitHub returned no pull request."))
}

/// One change to a pull request.
pub async fn perform(env: &Env, token: &str, facts: &PullFacts, action: &ForgeAction) -> CResult<()> {
    let (repo, number) = (&facts.repo, facts.number);
    match action {
        ForgeAction::AddLabels(labels) => {
            call(env, token, "POST", &format!("/repos/{repo}/issues/{number}/labels"), Some(json!({"labels": labels}))).await?;
        }
        ForgeAction::RemoveLabel(label) => {
            let name = crate::workspace::source_control::encode(label);
            call(env, token, "DELETE", &format!("/repos/{repo}/issues/{number}/labels/{name}"), None).await?;
        }
        ForgeAction::RequestReviewers(people) => {
            call(env, token, "POST", &format!("/repos/{repo}/pulls/{number}/requested_reviewers"), Some(json!({"reviewers": people})))
                .await?;
        }
        ForgeAction::Close => {
            call(env, token, "PATCH", &format!("/repos/{repo}/pulls/{number}"), Some(json!({"state": "closed"}))).await?;
        }
        ForgeAction::MarkReady | ForgeAction::MarkDraft => {
            if facts.node_id.is_empty() {
                return Err(ConnectorError::new("GitHub gave no id for this pull request."));
            }
            let mutation = if *action == ForgeAction::MarkReady { "markPullRequestReadyForReview" } else { "convertPullRequestToDraft" };
            let body = json!({
                "query": format!("mutation($id: ID!) {{ {mutation}(input: {{pullRequestId: $id}}) {{ pullRequest {{ isDraft }} }} }}"),
                "variables": {"id": facts.node_id},
            });
            let root = super::pulls::post_graphql(env, token, &body).await?;
            if let Some(message) = root["errors"][0]["message"].as_str() {
                return Err(ConnectorError::new(format!("GitHub: {message}")));
            }
        }
    }
    Ok(())
}
