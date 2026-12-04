//! Commando's voor Instellingen › Accounts & koppelingen: diensten koppelen met een sleutel of door in te loggen,
//! extra accounts, MCP-servers, GitLab-hosts, WhatsApp live, de accounts per chat en de iconen van de diensten.
//! Geheimen gaan alleen de kluis in; terug naar de interface komt nooit meer dan "staat erin".

use std::collections::{BTreeSet, HashMap};

use nook_core::connectors::accounts::{self, ServiceAccount};
use nook_core::connectors::actions::{self, ActionRuns, ActionsRepos, DispatchForm, RunDetail, Workflow};
use nook_core::connectors::cloud::{self, ServiceInfo};
use nook_core::connectors::github;
use nook_core::connectors::hub::Connector;
use nook_core::connectors::hub::ConnectorInfo;
use nook_core::connectors::mcp::{self, connector as mcp_store, McpServerConfig, McpTool, Pasted, Transport};
use nook_core::connectors::pull_batch_close;
use nook_core::connectors::pulls::{self, CiLog, PullRequestDetail, PullRequestList};
use nook_core::connectors::whatsapp::{link::LinkView, Conversation, WhatsAppSettings};
use nook_core::connectors::ConnectorError;
use nook_core::connectors::{brand, forge, gitlab};
use nook_core::i18n::tr;
use serde::Serialize;
use tauri::{AppHandle, Emitter, State};
use tauri_plugin_opener::OpenerExt;

use crate::connectors::Connectors;
use crate::state::AppState;

type Res<T> = Result<T, String>;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountView {
    id: String,
    label: String,
    title: String,
    identity: Option<String>,
    has_token: bool,
    primary: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServiceView {
    #[serde(flatten)]
    info: ServiceInfo,
    /// De waarde van velden die geen geheim zijn (een adres, een team-id).
    values: HashMap<String, String>,
    /// De geheime velden die al in de kluis staan.
    stored: Vec<String>,
    accounts: Vec<AccountView>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteView {
    #[serde(flatten)]
    service: mcp_store::RemoteService,
    /// De server die voor deze dienst is toegevoegd, als die er is.
    server: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct McpView {
    config: McpServerConfig,
    target: String,
    remote: bool,
    domain: Option<String>,
    signed_in: bool,
    tools: Vec<McpTool>,
}

/// Een bron van de Mac die hier niet (of nog niet) kan, met de reden.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalSource {
    id: &'static str,
    title: &'static str,
    reason: &'static str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Caps {
    desktop: bool,
    /// Een lokaal programma als MCP-server starten.
    stdio: bool,
    /// Inloggen via de browser en terug naar 127.0.0.1.
    browser_sign_in: bool,
    /// De login van de GitHub CLI overnemen.
    gh_cli: bool,
    /// "Koppel met GitHub" (device flow) is ingesteld.
    device_flow: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Overview {
    connectors: Vec<ConnectorInfo>,
    services: Vec<ServiceView>,
    remote: Vec<RemoteView>,
    mcp: Vec<McpView>,
    gitlab: Vec<String>,
    forges: Vec<String>,
    local: Vec<LocalSource>,
    caps: Caps,
}

const LOCAL: [LocalSource; 8] = [
    LocalSource { id: "calendar", title: "Agenda van het systeem", reason: "Apple Agenda bestaat hier niet, en de agenda's van Windows, GNOME of Android zijn (nog) niet te lezen. Koppel je agenda met een ICS-adres onder Andere agenda's: dat werkt voor Google, Outlook, iCloud en werkagenda's." },
    LocalSource { id: "reminders", title: "Herinneringen", reason: "Alleen op de Mac (Apple Herinneringen). Nook houdt zelf je open punten bij." },
    LocalSource { id: "notes", title: "Notities", reason: "Alleen op de Mac (Apple Notities)." },
    LocalSource { id: "mail", title: "Mail", reason: "Alleen op de Mac (Mail.app)." },
    LocalSource { id: "messages", title: "Berichten", reason: "Alleen op de Mac (iMessage)." },
    LocalSource { id: "bear", title: "Bear", reason: "Bear bestaat alleen voor de Mac en iOS." },
    LocalSource { id: "things", title: "Things", reason: "Things bestaat alleen voor de Mac en iOS." },
    LocalSource { id: "contacts", title: "Contacten", reason: "Alleen op de Mac (Apple Contacten)." },
];

fn caps() -> Caps {
    Caps {
        desktop: cfg!(desktop),
        stdio: mcp_store::stdio_supported(),
        browser_sign_in: cfg!(desktop),
        gh_cli: cfg!(desktop),
        device_flow: cfg!(desktop) && !github::CLIENT_ID.is_empty(),
    }
}

fn account_view(c: &Connectors, a: &ServiceAccount, service_title: &str) -> AccountView {
    AccountView {
        id: a.id.clone(),
        label: a.label.clone(),
        title: a.title(service_title),
        identity: a.identity.clone(),
        has_token: c.env.secret(&a.key("token")).is_some(),
        primary: a.is_primary(),
    }
}

fn service_views(c: &Connectors) -> Vec<ServiceView> {
    cloud::services()
        .into_iter()
        .map(|info| {
            let mut values = HashMap::new();
            let mut stored = vec![];
            for f in &info.fields {
                match c.env.secret(f.account) {
                    Some(v) if !f.secret => {
                        values.insert(f.account.to_string(), v);
                    }
                    Some(_) => stored.push(f.account.to_string()),
                    None => {}
                }
            }
            let accounts = if info.id == "github" {
                accounts::accounts(&c.env.store, "github").iter().map(|a| account_view(c, a, "GitHub")).collect()
            } else {
                vec![]
            };
            ServiceView { info, values, stored, accounts }
        })
        .collect()
}

fn mcp_views(c: &Connectors) -> Vec<McpView> {
    mcp_store::servers(&c.env.store)
        .into_iter()
        .map(|config| {
            let tools = c.hub.get(&config.source_id()).and_then(|_| mcp_tools_of(c, &config.id)).unwrap_or_default();
            let (domain, remote) = match &config.transport {
                Transport::Http { url } => (brand::mcp_domain(&config.name, None, Some(url)), true),
                Transport::Stdio { command, arguments } => (brand::mcp_domain(&config.name, Some((command, arguments)), None), false),
            };
            McpView { target: config.target(), remote, domain, signed_in: c.env.secret(&config.oauth_key()).is_some(), tools, config }
        })
        .collect()
}

fn mcp_tools_of(c: &Connectors, id: &str) -> Option<Vec<McpTool>> {
    let config = mcp_store::servers(&c.env.store).into_iter().find(|s| s.id == id)?;
    let connector = c.hub.get(&config.source_id())?;
    // Nook's tool names carry the server ("mcp_files_move_file") and the descriptions a "[Server] " prefix for the
    // model; the settings already name the server.
    let prefix = McpTool::nook_name(&config.id, "");
    let label = format!("[{}] ", config.name);
    Some(
        connector
            .tools(&nook_core::connectors::hub::Scope::default())
            .into_iter()
            .map(|t| McpTool {
                name: t.name.clone(),
                title: nook_core::agents::mcp_name::readable(t.name.strip_prefix(&prefix).unwrap_or(&t.name)),
                description: t.description.strip_prefix(&label).unwrap_or(&t.description).to_string(),
                input_schema: t.schema.clone(),
                read_only: t.kind == nook_core::brain::ToolKind::Read,
            })
            .collect(),
    )
}

#[tauri::command]
pub async fn connectors_overview(c: State<'_, Connectors>) -> Res<Overview> {
    let servers = mcp_store::servers(&c.env.store);
    Ok(Overview {
        connectors: c.hub.info(),
        services: service_views(&c),
        remote: mcp_store::REMOTE_SERVICES
            .iter()
            .map(|s| RemoteView {
                service: s.clone(),
                server: servers.iter().find(|x| x.service_id.as_deref() == Some(s.id)).map(|x| x.id.clone()),
            })
            .collect(),
        mcp: mcp_views(&c),
        gitlab: gitlab::hosts(&c.env.store, &*c.env.secrets),
        forges: forge::hosts(&c.env.store, &*c.env.secrets),
        local: LOCAL.into_iter().collect(),
        caps: caps(),
    })
}

fn info(c: &Connectors, id: &str) -> Option<ConnectorInfo> {
    c.hub.info().into_iter().find(|i| i.id == id)
}

/// Bewaart de velden van een dienst (alleen die van die dienst) en kijkt meteen of de verbinding werkt.
#[tauri::command]
pub async fn connector_save(c: State<'_, Connectors>, id: String, values: HashMap<String, String>) -> Res<Option<ConnectorInfo>> {
    let service = cloud::services().into_iter().find(|s| s.id == id).ok_or_else(|| format!("Onbekende dienst {id}"))?;
    for field in &service.fields {
        if let Some(value) = values.get(field.account) {
            // Een leeg geheim veld laat de bewaarde sleutel staan; een leeg gewoon veld wist hem.
            if value.trim().is_empty() && field.secret {
                continue;
            }
            c.env.secrets.write(field.account, value)?;
        }
    }
    c.env.store.set_on(&id, true);
    c.hub.refresh_now(&id).await;
    Ok(info(&c, &id))
}

/// Ontkoppelt een dienst: zijn sleutels gaan uit de kluis.
#[tauri::command]
pub async fn connector_disconnect(c: State<'_, Connectors>, id: String) -> Res<Option<ConnectorInfo>> {
    let service = cloud::services().into_iter().find(|s| s.id == id).ok_or_else(|| format!("Onbekende dienst {id}"))?;
    for field in &service.fields {
        c.env.secrets.remove(field.account)?;
    }
    c.hub.refresh_now(&id).await;
    Ok(info(&c, &id))
}

#[tauri::command]
pub async fn connector_toggle(c: State<'_, Connectors>, id: String, on: bool) -> Res<Option<ConnectorInfo>> {
    c.env.store.set_on(&id, on);
    if id.starts_with("mcp.") {
        c.sync_mcp();
    }
    c.hub.refresh_now(&id).await;
    Ok(info(&c, &id))
}

#[tauri::command]
pub async fn connector_refresh(c: State<'_, Connectors>, id: String) -> Res<Option<ConnectorInfo>> {
    c.hub.refresh_now(&id).await;
    Ok(info(&c, &id))
}

// Accounts

#[tauri::command]
pub async fn account_add(c: State<'_, Connectors>, service: String, label: String) -> Res<AccountView> {
    let account = accounts::add(&c.env.store, &service, &label);
    Ok(account_view(&c, &account, &brand_title(&service)))
}

fn brand_title(service: &str) -> String {
    nook_core::connectors::catalog::title(service)
}

#[tauri::command]
pub async fn account_rename(c: State<'_, Connectors>, id: String, label: String) -> Res<()> {
    accounts::rename(&c.env.store, &id, &label);
    c.hub.changed();
    Ok(())
}

/// Haalt een account weg met zijn token. Het hoofdaccount blijft bestaan, alleen zijn token gaat weg.
#[tauri::command]
pub async fn account_remove(c: State<'_, Connectors>, id: String) -> Res<()> {
    let account = accounts::account(&c.env.store, &id).ok_or("Dit account bestaat niet.")?;
    c.env.secrets.remove(&account.key("token"))?;
    accounts::remove(&c.env.store, &id);
    c.hub.refresh_now(&account.service).await;
    Ok(())
}

#[tauri::command]
pub async fn account_token(c: State<'_, Connectors>, id: String, token: String) -> Res<Option<ConnectorInfo>> {
    let account = accounts::account(&c.env.store, &id).ok_or("Dit account bestaat niet.")?;
    c.env.secrets.write(&account.key("token"), &token)?;
    c.env.store.set_on(&account.service, true);
    c.hub.refresh_now(&account.service).await;
    Ok(info(&c, &account.service))
}

// Koppel met GitHub

/// Neemt de login van de GitHub CLI over voor dit account.
#[tauri::command]
pub async fn github_cli(c: State<'_, Connectors>, account: String) -> Res<Option<ConnectorInfo>> {
    let target = accounts::account(&c.env.store, &account).ok_or("Dit account bestaat niet.")?;
    let token = tauri::async_runtime::spawn_blocking(github::cli_token).await.map_err(|e| e.to_string())??;
    c.env.secrets.write(&target.key("token"), &token).map_err(|_| "De kluis weigerde de sleutel. Probeer het nog eens.".to_string())?;
    c.env.store.set_on("github", true);
    c.hub.refresh_now("github").await;
    Ok(info(&c, "github"))
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct SignInEvent {
    service: String,
    ok: bool,
    message: String,
}

/// Start "Koppel met GitHub": geeft de code terug (de interface zet hem op het klembord), opent GitHub en wacht op
/// de bevestiging. Het resultaat komt als event `connector-signin`.
#[tauri::command]
pub async fn github_device_start(app: AppHandle, c: State<'_, Connectors>, account: String) -> Res<github::DeviceCode> {
    if github::CLIENT_ID.is_empty() {
        return Err("Koppel met GitHub is in deze versie nog niet ingesteld. Gebruik je GitHub CLI-login of plak een token.".into());
    }
    let target = accounts::account(&c.env.store, &account).ok_or("Dit account bestaat niet.")?;
    let code = github::request_code(&c.env, github::CLIENT_ID).await?;
    app.opener().open_url(&code.verification_uri, None::<&str>).map_err(|e| e.to_string())?;
    let (env, hub, pending) = (c.env.clone(), c.hub.clone(), code.clone());
    tauri::async_runtime::spawn(async move {
        let result = github::finish_device_flow(&env, github::CLIENT_ID, &pending, &target.key("token")).await;
        if result.is_ok() {
            env.store.set_on("github", true);
            hub.refresh_now("github").await;
        }
        let _ = app.emit(
            "connector-signin",
            SignInEvent {
                service: "github".into(),
                ok: result.is_ok(),
                message: result.err().map(|e| e.message).unwrap_or_else(|| "GitHub is gekoppeld.".into()),
            },
        );
    });
    Ok(code)
}

// Pull requests (Agents › Pull requests)

/// The pull requests of every GitHub account: yours, the ones for your review, and the ones in the watched
/// organizations and repositories.
#[tauri::command]
pub async fn github_pull_requests(c: State<'_, Connectors>, state: State<'_, AppState>) -> Res<PullRequestList> {
    let settings = state.settings();
    Ok(c.github.pull_request_list_with_options(&settings.watched_pull_requests, settings.watched_pull_requests_include_organizations).await)
}

const NO_GITHUB: &str = "Er is geen GitHub-account met een token gekoppeld. Koppel er een onder Instellingen › Accounts & koppelingen.";

fn pull_target(repo: &str, number: i64) -> Res<()> {
    if !github::is_repository(repo) || number <= 0 {
        return Err("Deze pull request bestaat niet.".into());
    }
    Ok(())
}

/// One pull request in full, read with the account it was listed under.
#[tauri::command]
pub async fn github_pull_request(c: State<'_, Connectors>, account: Option<String>, repo: String, number: i64) -> Res<PullRequestDetail> {
    pull_target(&repo, number)?;
    let (_, token) = c.github.token_for(account.as_deref()).ok_or(NO_GITHUB)?;
    Ok(pulls::load_detail(&c.env, &token, &repo, number).await?)
}

/// The steps and the end of the log of one GitHub Actions job of a pull request's checks, so a failing check can be read
/// in Nook instead of on GitHub.
#[tauri::command]
pub async fn github_ci_log(c: State<'_, Connectors>, account: Option<String>, repo: String, job: i64) -> Res<CiLog> {
    if !github::is_repository(&repo) || job <= 0 {
        return Err("Deze check bestaat niet.".into());
    }
    let (_, token) = c.github.token_for(account.as_deref()).ok_or(NO_GITHUB)?;
    Ok(pulls::load_ci_log(&c.env, &token, &repo, job).await?)
}

/// Merges a pull request after the user confirmed it in the view, through the same `github_merge_pr` action a plan
/// runs, with the account it was listed under and the head the view showed (`sha`). Written to the action log either
/// way.
#[allow(clippy::too_many_arguments)]
#[tauri::command]
pub async fn github_merge_pull_request(
    c: State<'_, Connectors>,
    state: State<'_, AppState>,
    account: Option<String>,
    repo: String,
    number: i64,
    method: String,
    sha: String,
) -> Res<String> {
    pull_target(&repo, number)?;
    if !pulls::MERGE_METHODS.contains(&method.as_str()) {
        return Err("Onbekende merge-methode.".into());
    }
    let (account, _) = c.github.token_for(account.as_deref()).ok_or(NO_GITHUB)?;
    let input = serde_json::json!({"repo": repo, "number": number, "method": method, "sha": sha, "account": account});
    let short: String = sha.chars().take(7).collect();
    let args = format!("{repo}#{number} · {method} · {short} · {account}");
    let result = c.github.execute("github_merge_pr", &input).await.unwrap_or_else(|| Err(ConnectorError::not_set_up("GitHub")));
    match result {
        Ok(text) => {
            state.store.audit("github_merge_pr", &args, &text);
            Ok(text)
        }
        Err(e) => {
            state.store.audit("github_merge_pr", &args, &format!("FOUT: {}", e.message));
            Err(e.message)
        }
    }
}

/// Approves, asks for changes on, or comments on a pull request, as the account it was listed under. Only after the
/// button in the view; written to the action log like a merge.
#[tauri::command]
pub async fn github_review_pull_request(
    c: State<'_, Connectors>,
    state: State<'_, AppState>,
    account: Option<String>,
    repo: String,
    number: i64,
    event: String,
    body: String,
) -> Res<String> {
    pull_target(&repo, number)?;
    let event = event.to_uppercase();
    if !["APPROVE", "REQUEST_CHANGES", "COMMENT"].contains(&event.as_str()) {
        return Err("Onbekende review-actie.".into());
    }
    let (account, _) = c.github.token_for(account.as_deref()).ok_or(NO_GITHUB)?;
    let input = serde_json::json!({"repo": repo, "number": number, "event": event, "body": body, "account": account});
    let args = format!("{repo}#{number} · {event} · {account}");
    let result = c.github.execute("github_review_pr", &input).await.unwrap_or_else(|| Err(ConnectorError::not_set_up("GitHub")));
    match result {
        Ok(text) => {
            state.store.audit("github_review_pr", &args, &text);
            Ok(text)
        }
        Err(e) => {
            state.store.audit("github_review_pr", &args, &format!("FOUT: {}", e.message));
            Err(e.message)
        }
    }
}

/// One pull request of a batch close: its repository, number and the account it is listed under.
#[derive(serde::Deserialize, Clone)]
pub struct CloseTarget {
    repo: String,
    number: i64,
    account: Option<String>,
}

/// Closes several pull requests one after the other (`PullRequestBatchClose` on the Mac), only after the confirmation in
/// the list's selection bar. With a comment, it is posted first and a pull request whose comment was refused stays open.
/// Every comment and close is written to the action log.
#[tauri::command]
pub async fn github_close_pull_requests(
    c: State<'_, Connectors>,
    state: State<'_, AppState>,
    targets: Vec<CloseTarget>,
    comment: Option<String>,
) -> Res<pull_batch_close::Report> {
    if targets.is_empty() || targets.len() > pull_batch_close::LIMIT {
        return Err(format!("Choose between 1 and {} pull requests.", pull_batch_close::LIMIT));
    }
    for t in &targets {
        pull_target(&t.repo, t.number)?;
    }
    let github = &c.github;
    let store = &state.store;
    let outcomes = pull_batch_close::run(
        targets,
        comment.as_deref(),
        |t, body| {
            let input = serde_json::json!({"repo": t.repo, "number": t.number, "body": body, "account": t.account});
            let args = format!("{}#{} · {}", t.repo, t.number, t.account.clone().unwrap_or_default());
            async move {
                let result = github.execute("github_comment_pr", &input).await.unwrap_or_else(|| Err(ConnectorError::not_set_up("GitHub")));
                match result {
                    Ok(text) => {
                        store.audit("github_comment_pr", &args, &text);
                        Ok(())
                    }
                    Err(e) => {
                        store.audit("github_comment_pr", &args, &format!("FOUT: {}", e.message));
                        Err(e.message)
                    }
                }
            }
        },
        |t| {
            let input = serde_json::json!({"repo": t.repo, "number": t.number, "account": t.account});
            let args = format!("{}#{} · {}", t.repo, t.number, t.account.clone().unwrap_or_default());
            async move {
                let result = github.execute("github_close_pr", &input).await.unwrap_or_else(|| Err(ConnectorError::not_set_up("GitHub")));
                match result {
                    Ok(text) => {
                        store.audit("github_close_pr", &args, &text);
                        Ok(())
                    }
                    Err(e) => {
                        store.audit("github_close_pr", &args, &format!("FOUT: {}", e.message));
                        Err(e.message)
                    }
                }
            }
        },
    )
    .await;
    Ok(pull_batch_close::report(&outcomes, |t| format!("{}#{}", t.repo, t.number)))
}

// GitHub Actions (Agents › Actions)

fn actions_repo(repo: &str) -> Res<()> {
    if !github::is_repository(repo) {
        return Err("Typ een repository als eigenaar/naam, bijvoorbeeld IAMichan/nook.".into());
    }
    Ok(())
}

/// The account tokens to try for a repository, the one that read it last first; an error when none is connected.
fn actions_tokens(c: &Connectors, account: Option<&str>) -> Res<Vec<(String, String)>> {
    let tokens = c.github.tokens_in_order(account);
    if tokens.is_empty() {
        return Err(NO_GITHUB.into());
    }
    Ok(tokens)
}

/// The repositories every GitHub account pushed to lately, for the picker on the Actions page. Not an error while
/// GitHub is not connected: the page says so itself.
#[tauri::command]
pub async fn github_actions_repos(c: State<'_, Connectors>) -> Res<ActionsRepos> {
    let tokens = c.github.tokens_in_order(None);
    if tokens.is_empty() {
        return Ok(ActionsRepos { available: false, repos: vec![] });
    }
    Ok(ActionsRepos { available: true, repos: actions::load_repos(&c.env, &tokens).await? })
}

/// The active workflows of a repository, for the chips above its runs.
#[tauri::command]
pub async fn github_actions_workflows(c: State<'_, Connectors>, account: Option<String>, repo: String) -> Res<Vec<Workflow>> {
    actions_repo(&repo)?;
    let tokens = actions_tokens(&c, account.as_deref())?;
    Ok(actions::load_workflows(&c.env, &tokens, &repo).await?)
}

/// The latest workflow runs of a repository: of one workflow or all, and all, only running or only failed ones.
#[tauri::command]
pub async fn github_actions_runs(
    c: State<'_, Connectors>,
    account: Option<String>,
    repo: String,
    workflow: Option<i64>,
    status: String,
) -> Res<ActionRuns> {
    actions_repo(&repo)?;
    if !actions::STATUS_FILTERS.contains(&status.as_str()) {
        return Err("Onbekend filter.".into());
    }
    let tokens = actions_tokens(&c, account.as_deref())?;
    Ok(actions::load_runs(&c.env, &tokens, &repo, workflow.filter(|w| *w > 0), &status).await?)
}

/// One workflow run with its jobs, for the detail view.
#[tauri::command]
pub async fn github_actions_run(c: State<'_, Connectors>, account: Option<String>, repo: String, run: i64) -> Res<RunDetail> {
    actions_repo(&repo)?;
    if run <= 0 {
        return Err("Deze run bestaat niet.".into());
    }
    let tokens = actions_tokens(&c, account.as_deref())?;
    Ok(actions::load_run(&c.env, &tokens, &repo, run).await?)
}

/// Re-runs a workflow run (`rerun`), only its failed jobs (`rerunFailed`), or cancels it (`cancel`); only after a click
/// in the view, and written to the action log either way.
#[tauri::command]
pub async fn github_actions_run_action(
    c: State<'_, Connectors>,
    state: State<'_, AppState>,
    account: Option<String>,
    repo: String,
    run: i64,
    action: String,
) -> Res<()> {
    actions_repo(&repo)?;
    if run <= 0 || actions::action_path(&action).is_none() {
        return Err("Deze actie bestaat niet.".into());
    }
    let tokens = actions_tokens(&c, account.as_deref())?;
    let tool = format!("github_actions_{action}");
    match actions::run_action(&c.env, &tokens, &repo, run, &action).await {
        Ok(used) => {
            state.store.audit(&tool, &format!("{repo} · run {run} · {used}"), "OK");
            Ok(())
        }
        Err(e) => {
            state.store.audit(&tool, &format!("{repo} · run {run}"), &format!("FOUT: {}", e.message));
            Err(e.message)
        }
    }
}

/// What the "Run workflow" form needs: the branches (default first) and the inputs of each workflow that can be started
/// by hand, read from its file at the default branch.
#[tauri::command]
pub async fn github_actions_dispatch_form(c: State<'_, Connectors>, account: Option<String>, repo: String) -> Res<DispatchForm> {
    actions_repo(&repo)?;
    let tokens = actions_tokens(&c, account.as_deref())?;
    Ok(actions::load_dispatch_form(&c.env, &tokens, &repo).await?)
}

/// What a dispatch answered: the account that started it and the new run, when GitHub said which one.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Dispatched {
    account: String,
    run: Option<i64>,
}

/// Starts a workflow (`workflow_dispatch`) on a branch with the inputs filled in on the form; only after a click on
/// "Run", and written to the action log either way.
#[tauri::command]
pub async fn github_actions_dispatch(
    c: State<'_, Connectors>,
    state: State<'_, AppState>,
    account: Option<String>,
    repo: String,
    workflow: i64,
    git_ref: String,
    inputs: std::collections::BTreeMap<String, String>,
) -> Res<Dispatched> {
    actions_repo(&repo)?;
    let git_ref = git_ref.trim().to_string();
    // GitHub takes at most 25 inputs; a ref is a branch or tag name.
    if workflow <= 0 || git_ref.is_empty() || git_ref.len() > 255 || git_ref.chars().any(char::is_control) || inputs.len() > 25 {
        return Err("Deze workflow kan zo niet starten.".into());
    }
    let tokens = actions_tokens(&c, account.as_deref())?;
    match actions::dispatch_workflow(&c.env, &tokens, &repo, workflow, &git_ref, &inputs).await {
        Ok((used, run)) => {
            state.store.audit("github_actions_dispatch", &format!("{repo} · workflow {workflow} · {git_ref} · {used}"), "OK");
            Ok(Dispatched { account: used, run })
        }
        Err(e) => {
            state.store.audit(
                "github_actions_dispatch",
                &format!("{repo} · workflow {workflow} · {git_ref}"),
                &format!("FOUT: {}", e.message),
            );
            Err(e.message)
        }
    }
}

/// Adds what was typed (one or more organizations or repositories, separated by commas or spaces) to the watch list.
#[tauri::command]
pub fn pull_watch_add(app: AppHandle, state: State<'_, AppState>, text: String) -> Res<Vec<String>> {
    let current = state.settings().watched_pull_requests;
    let updated = pulls::add_watched(&text, &current);
    if updated == current {
        return Err(if current.len() >= pulls::WATCH_LIMIT {
            format!("Je kunt tot {} organisaties en repositories volgen.", pulls::WATCH_LIMIT)
        } else {
            "Typ een organisatie (acme), een repository (acme/web) of een GitHub-link die nog niet in de lijst staat.".into()
        });
    }
    let saved = state.update_settings(|s| s.watched_pull_requests = updated);
    let _ = app.emit("settings-changed", &saved);
    Ok(saved.watched_pull_requests)
}

#[tauri::command]
pub fn pull_watch_remove(app: AppHandle, state: State<'_, AppState>, entry: String) -> Vec<String> {
    let saved = state.update_settings(|s| s.watched_pull_requests.retain(|e| *e != entry));
    let _ = app.emit("settings-changed", &saved);
    saved.watched_pull_requests
}

// MCP

#[tauri::command]
pub async fn mcp_paste(text: String) -> Pasted {
    mcp::parse_pasted(&text)
}

/// Voegt een server toe: een opdracht (lokaal programma) of een https-adres. Sleutels gaan naar de kluis.
#[tauri::command]
pub async fn mcp_add(c: State<'_, Connectors>, name: String, target: String, remote: bool, secrets: String) -> Res<String> {
    let transport = mcp::transport_for(&target, remote)?;
    let config = mcp_store::add(&c.env, &name, transport, &mcp::parse_secrets(&secrets), false, None)?;
    c.sync_mcp();
    Ok(config.id)
}

#[tauri::command]
pub async fn mcp_remove(c: State<'_, Connectors>, id: String) -> Res<()> {
    if let Some(config) = mcp_store::servers(&c.env.store).into_iter().find(|s| s.id == id) {
        if config.signs_in() {
            mcp_store::sign_out(&c.env, &config).await;
        }
    }
    mcp_store::remove(&c.env, &id);
    c.sync_mcp();
    Ok(())
}

#[tauri::command]
pub async fn mcp_set_enabled(c: State<'_, Connectors>, id: String, enabled: bool) -> Res<()> {
    mcp_store::set_enabled(&c.env.store, &id, enabled);
    c.sync_mcp();
    Ok(())
}

/// Start de server opnieuw en geeft zijn tools; een fout komt terug als zin.
#[tauri::command]
pub async fn mcp_test(c: State<'_, Connectors>, id: String) -> Res<Vec<McpTool>> {
    let config = mcp_store::servers(&c.env.store).into_iter().find(|s| s.id == id).ok_or("Deze server bestaat niet meer.")?;
    let probe = mcp::McpConnector::new(c.env.clone(), config.clone());
    let result = probe.test().await;
    probe.disconnect().await;
    c.hub.refresh_now(&config.source_id()).await;
    result.map_err(|e| e.message)
}

async fn sign_in(app: &AppHandle, c: &Connectors, config: &McpServerConfig) -> Res<()> {
    if !cfg!(desktop) {
        return Err("Inloggen via de browser kan op Android nog niet. Gebruik een sleutel.".into());
    }
    let opener = app.clone();
    mcp_store::sign_in(&c.env, config, move |url| opener.opener().open_url(url, None::<&str>).map_err(|e| e.to_string()))
        .await
        .map_err(|e| e.message)?;
    c.env.store.set_on(&config.source_id(), true);
    c.sync_mcp();
    c.hub.refresh_now(&config.source_id()).await;
    Ok(())
}

/// Verbindt een ingebouwde dienst via zijn officiële MCP-server: toevoegen, inloggen in de browser, terug.
/// Een eerste poging die niet lukt, laat niets achter.
#[tauri::command]
pub async fn mcp_connect_service(app: AppHandle, c: State<'_, Connectors>, service: String) -> Res<()> {
    connect_service(&app, &c, &service).await
}

async fn connect_service(app: &AppHandle, c: &Connectors, service: &str) -> Res<()> {
    let remote = mcp_store::REMOTE_SERVICES.iter().find(|s| s.id == service).ok_or_else(|| format!("Onbekende dienst {service}"))?;
    let existing = mcp_store::servers(&c.env.store).into_iter().find(|s| s.service_id.as_deref() == Some(remote.id));
    let config = match &existing {
        Some(e) => e.clone(),
        None => mcp_store::add(&c.env, remote.name, Transport::Http { url: remote.url.into() }, &[], true, Some(remote.id))?,
    };
    let result = sign_in(app, c, &config).await;
    if result.is_err() && existing.is_none() {
        mcp_store::remove(&c.env, &config.id);
        c.sync_mcp();
    }
    result
}

/// "Herstel" on a key-based service that also has its own sign-in page (Notion, Stripe, Vercel): sign in on that page
/// instead of asking for a new key. Once signed in, the expired key is removed so the signed-in connection takes over.
#[tauri::command]
pub async fn connector_repair_sign_in(app: AppHandle, c: State<'_, Connectors>, service: String) -> Res<()> {
    let info = cloud::services().into_iter().find(|s| s.id == service).ok_or_else(|| format!("Onbekende dienst {service}"))?;
    connect_service(&app, &c, &service).await?;
    for field in info.fields.iter().filter(|f| f.secret) {
        c.env.secrets.remove(field.account)?;
    }
    c.hub.refresh_now(&service).await;
    Ok(())
}

/// Opnieuw inloggen bij een server (verlopen inlog).
#[tauri::command]
pub async fn mcp_sign_in(app: AppHandle, c: State<'_, Connectors>, id: String) -> Res<()> {
    let config = mcp_store::servers(&c.env.store).into_iter().find(|s| s.id == id).ok_or("Deze server bestaat niet meer.")?;
    sign_in(&app, &c, &config).await
}

// GitLab

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitLabSaved {
    host: String,
    hosts: Vec<String>,
    check: gitlab::TokenCheck,
}

/// Checks the token with GitLab first and only then stores it: a token GitLab refuses is never saved, one that cannot
/// be checked yet (offline, VPN) is.
#[tauri::command]
pub async fn gitlab_save(c: State<'_, Connectors>, host: String, token: String) -> Res<GitLabSaved> {
    let (host, check) = gitlab::verify_and_save(&c.env.http, &c.env.store, &*c.env.secrets, &host, &token).await?;
    Ok(GitLabSaved { host, hosts: gitlab::hosts(&c.env.store, &*c.env.secrets), check })
}

/// Asks the host whose stored token this is, for the row and the manage sheet.
#[tauri::command]
pub async fn gitlab_check(c: State<'_, Connectors>, host: String) -> Res<gitlab::TokenCheck> {
    let token = gitlab::token(&*c.env.secrets, &host).ok_or("Voor deze host staat geen token in je kluis.")?;
    Ok(gitlab::check(&c.env.http, &host, &token).await)
}

#[tauri::command]
pub async fn gitlab_remove(c: State<'_, Connectors>, host: String) -> Res<Vec<String>> {
    gitlab::remove(&c.env.store, &*c.env.secrets, &host);
    Ok(gitlab::hosts(&c.env.store, &*c.env.secrets))
}

// Other code hosts (Gitea / Forgejo / Codeberg, GitCafe, Bitbucket, Azure DevOps)

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ForgeSaved {
    host: String,
    hosts: Vec<String>,
    check: Option<forge::ForgeTokenCheck>,
}

/// Verifies a code-host token where supported (Gitea, Bitbucket) and stores it in the keychain.
#[tauri::command]
pub async fn forge_save(c: State<'_, Connectors>, kind: forge::CodeHostKind, host: String, token: String) -> Res<ForgeSaved> {
    let (host, check) = forge::verify_and_save(&c.env.http, &c.env.store, &*c.env.secrets, kind, &host, &token).await?;
    Ok(ForgeSaved { host, hosts: forge::hosts(&c.env.store, &*c.env.secrets), check })
}

/// Checks a stored code-host token against its host's `/user` endpoint.
#[tauri::command]
pub async fn forge_check(c: State<'_, Connectors>, kind: forge::CodeHostKind, host: String) -> Res<forge::ForgeTokenCheck> {
    let token = forge::token(&*c.env.secrets, &host).ok_or_else(|| {
        tr("Voor deze host staat geen token in je kluis.", "No token is stored in your keychain for this host.").to_string()
    })?;
    Ok(forge::check_token(&c.env.http, kind, &host, &token).await)
}

#[tauri::command]
pub async fn forge_remove(c: State<'_, Connectors>, host: String) -> Res<Vec<String>> {
    forge::remove(&c.env.store, &*c.env.secrets, &host);
    Ok(forge::hosts(&c.env.store, &*c.env.secrets))
}

// WhatsApp live

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WhatsAppView {
    #[serde(flatten)]
    view: LinkView,
    settings: WhatsAppSettings,
    has_credential: bool,
    desktop: bool,
}

#[tauri::command]
pub async fn whatsapp_view(c: State<'_, Connectors>) -> Res<WhatsAppView> {
    let mut view = c.whatsapp.view();
    view.gowa_running = c.whatsapp.gowa_running();
    Ok(WhatsAppView { view, settings: c.whatsapp.settings(), has_credential: c.whatsapp.has_credential(), desktop: cfg!(desktop) })
}

#[tauri::command]
pub async fn whatsapp_save(c: State<'_, Connectors>, settings: WhatsAppSettings) -> Res<()> {
    let mut settings = settings;
    if !cfg!(desktop) {
        settings.auto_start = false;
    }
    // What Settings › WhatsApp does not edit stays as stored: the accounts and what Nook installed.
    c.env.store.update(|cfg| {
        let kept = std::mem::take(&mut cfg.whatsapp);
        settings.accounts = kept.accounts;
        settings.main_name = kept.main_name;
        settings.gowa_version = kept.gowa_version;
        cfg.whatsapp = settings;
    });
    c.whatsapp_accounts.settings_changed();
    Ok(())
}

#[tauri::command]
pub async fn whatsapp_credential(c: State<'_, Connectors>, value: String) -> Res<()> {
    c.whatsapp.set_credential(&value).map_err(|e| e.message)
}

#[tauri::command]
pub async fn whatsapp_test(c: State<'_, Connectors>) -> Res<String> {
    Ok(c.whatsapp.test_connection().await)
}

/// De gesprekken die de interface toont (geen stille groepen, geen genegeerde chats).
#[tauri::command]
pub async fn whatsapp_chats(c: State<'_, Connectors>) -> Res<Vec<Conversation>> {
    Ok(c.whatsapp_accounts.links().iter().flat_map(|l| l.visible()).collect())
}

/// Every chat for the Chats tab: those with messages here and the rest of the phone's chats, hidden ones left out.
#[tauri::command]
pub async fn whatsapp_chat_list(c: State<'_, Connectors>) -> Res<Vec<Conversation>> {
    let mut all: Vec<Conversation> = c.whatsapp_accounts.links().iter().flat_map(|l| l.chat_list()).collect();
    all.sort_by_key(|c| std::cmp::Reverse(c.last_activity));
    Ok(all)
}

/// Een antwoord dat de gebruiker zelf typte (geen plan nodig: de gebruiker drukte zelf op Versturen).
#[tauri::command]
pub async fn whatsapp_reply(c: State<'_, Connectors>, chat: String, text: String) -> Res<String> {
    c.wa(&chat).send(&text, &chat).await.map_err(|e| e.message)
}

#[tauri::command]
pub async fn whatsapp_mark_read(c: State<'_, Connectors>, chat: String) -> Res<()> {
    c.wa(&chat).mark_read(&chat);
    Ok(())
}

#[tauri::command]
pub async fn whatsapp_ignore(c: State<'_, Connectors>, chat: String) -> Res<()> {
    c.wa(&chat).ignore(&chat);
    Ok(())
}

#[tauri::command]
pub async fn whatsapp_unmute(c: State<'_, Connectors>) -> Res<()> {
    c.whatsapp.update_settings(|s| s.ignored.clear());
    Ok(())
}

// Accounts per chat

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatAccount {
    id: String,
    title: String,
    allowed: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatService {
    service: String,
    title: String,
    accounts: Vec<ChatAccount>,
}

/// De diensten met meer dan één account, en welke deze chat mag gebruiken.
#[tauri::command]
pub async fn chat_accounts(c: State<'_, Connectors>, nook_id: String) -> Res<Vec<ChatService>> {
    let excluded = c.env.store.excluded_accounts(&nook_id);
    let mut out = vec![];
    for service in ["github"] {
        let list: Vec<ServiceAccount> =
            accounts::accounts(&c.env.store, service).into_iter().filter(|a| c.env.secret(&a.key("token")).is_some()).collect();
        if list.len() < 2 {
            continue;
        }
        let title = brand_title(service);
        out.push(ChatService {
            service: service.into(),
            accounts: list
                .iter()
                .map(|a| ChatAccount { id: a.id.clone(), title: a.title(&title), allowed: !excluded.contains(&a.id) })
                .collect(),
            title,
        });
    }
    Ok(out)
}

#[tauri::command]
pub async fn chat_accounts_set(c: State<'_, Connectors>, nook_id: String, excluded: Vec<String>) -> Res<()> {
    c.env.store.set_excluded_accounts(&nook_id, excluded.into_iter().collect::<BTreeSet<_>>());
    Ok(())
}

// Iconen

/// Het icoon van een dienst, van zijn eigen website (zoals op de Mac), als data-URL. Eén keer opgehaald en bewaard.
#[tauri::command]
pub async fn service_icon(domain: String) -> Option<String> {
    nook_core::connectors::brand::icon(&domain).await
}

/// One upcoming event for Home's inbox, from the calendars' cache (no network).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpcomingEvent {
    title: String,
    start: chrono::DateTime<chrono::Utc>,
    end: chrono::DateTime<chrono::Utc>,
    all_day: bool,
    location: String,
    calendar: String,
}

/// The events that start within `hours` from now, soonest first, from every active calendar's cache.
#[tauri::command]
pub fn agenda_upcoming(c: State<'_, Connectors>, hours: i64) -> Vec<UpcomingEvent> {
    let now = chrono::Utc::now();
    let until = now + chrono::Duration::hours(hours.clamp(1, 24 * 7));
    let mut events: Vec<UpcomingEvent> = c
        .hub
        .active()
        .iter()
        .flat_map(|calendar| calendar.cached_agenda())
        .filter(|e| e.start >= now && e.start <= until)
        .map(|e| UpcomingEvent {
            title: e.title,
            start: e.start,
            end: e.end,
            all_day: e.all_day,
            location: e.location,
            calendar: e.calendar,
        })
        .collect();
    events.sort_by_key(|e| e.start);
    events.dedup_by(|a, b| a.title == b.title && a.start == b.start);
    events
}
