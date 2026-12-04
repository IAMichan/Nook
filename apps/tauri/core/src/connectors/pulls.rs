//! The pull requests under Agents › Pull requests: the list of every connected GitHub account (yours, the ones for your
//! review, and the ones in the organizations and repositories you watch), and one pull request read in full for the
//! detail view. Port of `PullRequestGraphQL`, `PullRequestWatchList`, `GitHubPullRequestList`, `PullRequestDetail` and
//! `GitHubPullRequestDetail` on the Mac. Reading only; merging runs through the `github_merge_pr` action
//! (`GitHub::execute`), with `merge_body` and `merge_error` from here.

use std::collections::HashSet;

use chrono::{DateTime, Utc};
use futures_util::future::join_all;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::github::{api, Ci};
use super::hub::Env;
use super::{date, github_markdown, int, link, list, CResult, ConnectorError, ErrorKind};

/// Where a pull request stands: still open, closed without merging, or merged.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum PullState {
    #[default]
    Open,
    Closed,
    Merged,
}

/// What the reviewers decided so far (GitHub's `reviewDecision`); `None` when the repository asks for no review.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ReviewDecision {
    #[default]
    None,
    Approved,
    ChangesRequested,
    Required,
}

/// One pull request in the list.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestItem {
    pub repo: String,
    pub number: i64,
    pub title: String,
    pub url: Option<String>,
    pub draft: bool,
    pub updated: Option<DateTime<Utc>>,
    pub author: String,
    #[serde(default)]
    pub ci: Ci,
    /// A list saved before states existed only held open pull requests.
    #[serde(default)]
    pub state: PullState,
    #[serde(default)]
    pub review: ReviewDecision,
    /// Comments and reviews on the conversation.
    #[serde(default)]
    pub comments: i64,
    #[serde(default)]
    pub additions: i64,
    #[serde(default)]
    pub deletions: i64,
    /// A merge conflict with the base branch.
    #[serde(default)]
    pub conflicting: bool,
}

/// One open issue assigned to you.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IssueItem {
    pub repo: String,
    pub number: i64,
    pub title: String,
    pub url: Option<String>,
    pub updated: Option<DateTime<Utc>>,
    pub author: String,
    pub comments: i64,
    pub labels: Vec<String>,
}

impl PullRequestItem {
    pub fn id(&self) -> String {
        format!("{}#{}", self.repo, self.number)
    }
}

/// The pull requests of one GitHub account.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountPullRequests {
    /// The account's id ("github", "github.werk").
    pub id: String,
    /// How the account is named in Nook: its label, else its login.
    pub name: String,
    pub login: String,
    pub mine: Vec<PullRequestItem>,
    pub reviews: Vec<PullRequestItem>,
    /// The open issues assigned to you.
    #[serde(default)]
    pub issues: Vec<IssueItem>,
    /// Set when this account could not be read (token rejected, no connection).
    pub error: Option<String>,
    pub error_kind: Option<ErrorKind>,
    /// The other pull requests in the watched organizations and repositories.
    #[serde(default)]
    pub watched: Vec<PullRequestItem>,
    /// Watched entries this account could not search (a typo, or no access with this account).
    #[serde(default)]
    pub unreadable: Vec<String>,
}

/// The list for the view: whether GitHub is connected at all, and every account in the order they are set up.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestList {
    pub available: bool,
    pub accounts: Vec<AccountPullRequests>,
}

// The watch list

/// Each entry costs two searches per refresh; this keeps a refresh cheap and well inside GitHub's limits.
pub const WATCH_LIMIT: usize = 20;

fn is_owner(text: &str) -> bool {
    (1..=39).contains(&text.len()) && !text.starts_with('-') && text.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
}

fn is_repo(text: &str) -> bool {
    (1..=100).contains(&text.len()) && text != "." && text != ".." && text.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
}

/// "acme", "acme/web", "@acme", "github.com/acme/web" or "https://github.com/acme/web/pull/3" → "acme" or "acme/web";
/// `None` for anything that is not a GitHub owner or repository name.
pub fn normalize_watch(text: &str) -> Option<String> {
    let mut value = text.trim().to_string();
    for prefix in ["https://", "http://", "www.", "github.com/", "@"] {
        if value.to_lowercase().starts_with(prefix) {
            value = value[prefix.len()..].to_string();
        }
    }
    let parts: Vec<&str> = value.split('/').filter(|p| !p.is_empty()).collect();
    let owner = parts.first().filter(|o| is_owner(o))?;
    let Some(repo) = parts.get(1) else { return Some(owner.to_string()) };
    let repo = if repo.to_lowercase().ends_with(".git") { &repo[..repo.len() - 4] } else { repo };
    is_repo(repo).then(|| format!("{owner}/{repo}"))
}

/// The entries added to a list (separated by commas or spaces), normalized, without ones already in it (GitHub names
/// ignore case), up to `WATCH_LIMIT`.
pub fn add_watched(text: &str, current: &[String]) -> Vec<String> {
    let mut result = current.to_vec();
    for piece in text.split(|c: char| c == ',' || c.is_whitespace()).filter(|p| !p.is_empty()) {
        if result.len() >= WATCH_LIMIT {
            break;
        }
        let Some(entry) = normalize_watch(piece) else { continue };
        if !result.iter().any(|e| e.eq_ignore_ascii_case(&entry)) {
            result.push(entry);
        }
    }
    result
}

const USER_PREFIX: &str = "user:";

/// The entry for the repositories an account owns itself (`"user:ada"`): `org:` finds nothing for a personal account,
/// so without it someone else's pull request on one of your own repositories never showed.
pub fn own_repositories(login: &str) -> Option<String> {
    let owner = normalize_watch(login)?;
    if owner.contains('/') {
        return None;
    }
    Some(format!("{USER_PREFIX}{owner}"))
}

/// The typed entries, then the organizations you belong to that none of them names yet (case-insensitive), up to
/// `WATCH_LIMIT` in all, plus the account's own repositories when `owner` is valid.
pub fn including_organizations(organizations: &[String], list: &[String], owner: Option<&str>) -> Vec<String> {
    let mut result = list.to_vec();
    for organization in organizations {
        if result.len() >= WATCH_LIMIT {
            break;
        }
        let Some(normalized) = normalize_watch(organization) else { continue };
        if normalized != *organization || normalized.contains('/') {
            continue;
        }
        if !result.iter().any(|e| e.eq_ignore_ascii_case(&normalized)) {
            result.push(normalized);
        }
    }
    if let Some(own) = owner.and_then(own_repositories) {
        result.push(own);
    }
    result
}

/// The search for one entry's open or closed pull requests.
pub fn watch_search(entry: &str, closed: bool) -> String {
    let scope = if entry.starts_with(USER_PREFIX) {
        entry.to_string()
    } else if entry.contains('/') {
        format!("repo:{entry}")
    } else {
        format!("org:{entry}")
    };
    format!("is:pr {} archived:false {scope} sort:updated-desc", if closed { "is:closed" } else { "is:open" })
}

/// The organizations you belong to, as two requests: your memberships (needs `read:org`) and the owners of the
/// organization repositories you can reach (needs only `repo`). Matches macOS `PullRequestGraphQL.organizationBodies`.
pub fn organization_bodies() -> [Value; 2] {
    [
        json!({"query": "query NookOrganizations { viewer { login organizations(first: 100) { nodes { login } } } }"}),
        json!({"query": "query NookOrganizationRepositories { viewer { login repositories(first: 100, affiliations: [ORGANIZATION_MEMBER], ownerAffiliations: [OWNER, ORGANIZATION_MEMBER, COLLABORATOR], orderBy: {field: PUSHED_AT, direction: DESC}) { nodes { owner { login } } } } }"}),
    ]
}

/// The organization logins in one of those answers, in order, each once and never your own login. Empty when refused.
pub fn parse_organizations(root: &Value) -> Vec<String> {
    let Some(viewer) = root.get("data").and_then(|d| d.get("viewer")).filter(|v| v.is_object()) else {
        return vec![];
    };
    let me = viewer["login"].as_str().unwrap_or("").to_ascii_lowercase();
    let mut seen: HashSet<String> = HashSet::new();
    if !me.is_empty() {
        seen.insert(me);
    }
    let mut out = Vec::new();
    for node in list(&viewer["organizations"]["nodes"]) {
        if let Some(login) = node["login"].as_str().filter(|s| !s.is_empty()) {
            if seen.insert(login.to_ascii_lowercase()) {
                out.push(login.to_string());
            }
        }
    }
    for node in list(&viewer["repositories"]["nodes"]) {
        if let Some(login) = node["owner"]["login"].as_str().filter(|s| !s.is_empty()) {
            if seen.insert(login.to_ascii_lowercase()) {
                out.push(login.to_string());
            }
        }
    }
    out
}

// GraphQL

const ISSUE_FRAGMENT: &str = "fragment issue on Issue {
  number title url updatedAt
  author { login }
  repository { nameWithOwner }
  comments { totalCount }
  labels(first: 4) { nodes { name } }
}";

const ROW_FRAGMENT: &str = "fragment row on PullRequest {
  number title url isDraft updatedAt state reviewDecision mergeable additions deletions
  comments { totalCount }
  author { login }
  repository { nameWithOwner }
  commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
}";

/// Four aliased searches in one request: yours and the ones waiting for your review while open; yours and the ones you
/// reviewed once closed or merged. Each row carries its state and CI as the rolled-up state of its latest commit.
pub fn graphql_body() -> Value {
    let query = format!(
        "query NookPullRequests($mine: String!, $reviews: String!, $mineClosed: String!, $reviewsClosed: String!, $issues: String!) {{
  viewer {{ login }}
  mine: search(query: $mine, type: ISSUE, first: 50) {{ nodes {{ ...row }} }}
  reviews: search(query: $reviews, type: ISSUE, first: 50) {{ nodes {{ ...row }} }}
  mineClosed: search(query: $mineClosed, type: ISSUE, first: 30) {{ nodes {{ ...row }} }}
  reviewsClosed: search(query: $reviewsClosed, type: ISSUE, first: 30) {{ nodes {{ ...row }} }}
  issues: search(query: $issues, type: ISSUE, first: 30) {{ nodes {{ ...issue }} }}
}}
{ROW_FRAGMENT}
{ISSUE_FRAGMENT}"
    );
    json!({"query": query, "variables": {
        "mine": "is:pr is:open archived:false author:@me sort:updated-desc",
        "reviews": "is:pr is:open archived:false review-requested:@me sort:updated-desc",
        "mineClosed": "is:pr is:closed archived:false author:@me sort:updated-desc",
        "reviewsClosed": "is:pr is:closed archived:false reviewed-by:@me -author:@me sort:updated-desc",
        "issues": "is:issue is:open archived:false assignee:@me sort:updated-desc"
    }})
}

fn alias(index: usize, closed: bool) -> String {
    format!("w{index}{}", if closed { "Closed" } else { "" })
}

/// The watched entries in one request: an open and a closed search per entry, aliased by position.
pub fn watch_body(entries: &[String]) -> Value {
    let mut declarations = vec![];
    let mut fields = vec![];
    let mut variables = serde_json::Map::new();
    for (index, entry) in entries.iter().enumerate() {
        for closed in [false, true] {
            let name = alias(index, closed);
            declarations.push(format!("${name}: String!"));
            fields.push(format!(
                "  {name}: search(query: ${name}, type: ISSUE, first: {}) {{ nodes {{ ...row }} }}",
                if closed { 20 } else { 50 }
            ));
            variables.insert(name, json!(watch_search(entry, closed)));
        }
    }
    let query = format!("query NookWatchedPullRequests({}) {{\n{}\n}}\n{ROW_FRAGMENT}", declarations.join(", "), fields.join("\n"));
    json!({"query": query, "variables": variables})
}

pub fn rollup(state: Option<&str>) -> Ci {
    match state {
        Some("SUCCESS") => Ci::Passing,
        Some("FAILURE" | "ERROR") => Ci::Failing,
        Some("PENDING" | "EXPECTED") => Ci::Pending,
        _ => Ci::Unknown,
    }
}

pub fn pull_state(state: Option<&str>) -> PullState {
    match state {
        Some("MERGED") => PullState::Merged,
        Some("CLOSED") => PullState::Closed,
        _ => PullState::Open,
    }
}

fn payload(root: &Value) -> CResult<&Value> {
    root.get("data").filter(|d| d.is_object()).ok_or_else(|| {
        let message = root["errors"][0]["message"].as_str().unwrap_or("GitHub returned no data.");
        ConnectorError::new(format!("GitHub: {message}"))
    })
}

fn rows(search: &Value) -> Vec<PullRequestItem> {
    list(&search["nodes"])
        .iter()
        .filter_map(|n| {
            Some(PullRequestItem {
                repo: n["repository"]["nameWithOwner"].as_str()?.to_string(),
                number: int(&n["number"])?,
                title: n["title"].as_str().unwrap_or("Untitled").into(),
                url: link(n["url"].as_str()),
                draft: n["isDraft"].as_bool().unwrap_or(false),
                updated: date(&n["updatedAt"]),
                author: n["author"]["login"].as_str().unwrap_or("").into(),
                ci: rollup(list(&n["commits"]["nodes"]).last().and_then(|c| c["commit"]["statusCheckRollup"]["state"].as_str())),
                state: pull_state(n["state"].as_str()),
                review: review_decision(n["reviewDecision"].as_str()),
                comments: int(&n["comments"]["totalCount"]).unwrap_or(0),
                additions: int(&n["additions"]).unwrap_or(0),
                deletions: int(&n["deletions"]).unwrap_or(0),
                conflicting: n["mergeable"].as_str() == Some("CONFLICTING"),
            })
        })
        .collect()
}

pub fn review_decision(value: Option<&str>) -> ReviewDecision {
    match value {
        Some("APPROVED") => ReviewDecision::Approved,
        Some("CHANGES_REQUESTED") => ReviewDecision::ChangesRequested,
        Some("REVIEW_REQUIRED") => ReviewDecision::Required,
        _ => ReviewDecision::None,
    }
}

fn issue_rows(search: &Value) -> Vec<IssueItem> {
    list(&search["nodes"])
        .iter()
        .filter_map(|n| {
            Some(IssueItem {
                repo: n["repository"]["nameWithOwner"].as_str()?.to_string(),
                number: int(&n["number"])?,
                title: n["title"].as_str().unwrap_or("Untitled").into(),
                url: link(n["url"].as_str()),
                updated: date(&n["updatedAt"]),
                author: n["author"]["login"].as_str().unwrap_or("").into(),
                comments: int(&n["comments"]["totalCount"]).unwrap_or(0),
                labels: list(&n["labels"]["nodes"]).iter().filter_map(|l| l["name"].as_str().map(String::from)).collect(),
            })
        })
        .collect()
}

/// Your login and both lists, open pull requests first, then the closed and merged ones. GitHub's own message when the
/// query failed as a whole.
/// Your login, your pull requests, the ones waiting for your review, and the issues assigned to you.
type Overview = (String, Vec<PullRequestItem>, Vec<PullRequestItem>, Vec<IssueItem>);

pub fn parse_graphql(root: &Value) -> CResult<Overview> {
    let data = payload(root)?;
    let mut mine = rows(&data["mine"]);
    mine.extend(rows(&data["mineClosed"]));
    let mut reviews = rows(&data["reviews"]);
    reviews.extend(rows(&data["reviewsClosed"]));
    Ok((data["viewer"]["login"].as_str().unwrap_or("").to_string(), mine, reviews, issue_rows(&data["issues"])))
}

/// Open ones first, each part newest first, every pull request once.
fn open_first(items: Vec<PullRequestItem>) -> Vec<PullRequestItem> {
    let (mut open, mut closed): (Vec<_>, Vec<_>) = items.into_iter().partition(|i| i.state == PullState::Open);
    open.sort_by_key(|i| std::cmp::Reverse(i.updated));
    closed.sort_by_key(|i| std::cmp::Reverse(i.updated));
    let mut seen = HashSet::new();
    open.into_iter().chain(closed).filter(|i| seen.insert(i.id())).collect()
}

/// The watched pull requests, and the entries GitHub would not search (their alias came back empty).
pub fn parse_watched(root: &Value, entries: &[String]) -> CResult<(Vec<PullRequestItem>, Vec<String>)> {
    let data = payload(root)?;
    let mut items = vec![];
    let mut unreadable = vec![];
    for (index, entry) in entries.iter().enumerate() {
        let open = &data[alias(index, false)];
        if !open.is_object() {
            unreadable.push(entry.clone());
            continue;
        }
        items.extend(rows(open));
        items.extend(rows(&data[alias(index, true)]));
    }
    Ok((open_first(items), unreadable))
}

pub(super) async fn post_graphql(env: &Env, token: &str, body: &Value) -> CResult<Value> {
    let url = format!("{}/graphql", api());
    let (status, bytes) = env.http.send("POST", &url, &[("Authorization", format!("Bearer {token}"))], Some(body), "GitHub").await?;
    match status {
        200..=299 => serde_json::from_slice(&bytes).map_err(|_| ConnectorError::new("GitHub gaf een onverwacht antwoord.")),
        403 if env.http.budget.paused_until(&url, Utc::now()).is_some() => {
            let until = env.http.budget.paused_until(&url, Utc::now()).unwrap_or_else(Utc::now);
            Err(super::ForgeRateBudget::local_refusal(&url, until))
        }
        401 | 403 => Err(ConnectorError::kind(
            "De inloggegevens werden geweigerd. Controleer ze bij Instellingen › Accounts & koppelingen.",
            ErrorKind::Auth,
        )),
        429 => Err(ConnectorError::kind("Te veel verzoeken. Nook probeert het zo opnieuw.", ErrorKind::RateLimited)),
        s => Err(ConnectorError::new(format!("GitHub gaf een fout ({s})."))),
    }
}

async fn watched_once(env: &Env, token: &str, entries: &[String]) -> CResult<(Vec<PullRequestItem>, Vec<String>)> {
    parse_watched(&post_graphql(env, token, &watch_body(entries)).await?, entries)
}

/// The watched entries in one request. When GitHub turns the request down as a whole (one entry it cannot search can
/// do that), each entry is asked on its own, so only the entries that fail are left out.
async fn fetch_watched(env: &Env, token: &str, entries: &[String]) -> (Vec<PullRequestItem>, Vec<String>) {
    if entries.is_empty() {
        return (vec![], vec![]);
    }
    match watched_once(env, token, entries).await {
        Ok(result) => result,
        // Only GitHub refusing the query points at an entry; a lost connection or a rate limit says nothing about one.
        Err(e) if e.kind != ErrorKind::Other => (vec![], vec![]),
        Err(_) if entries.len() == 1 => (vec![], entries.to_vec()),
        Err(_) => {
            let parts = join_all(entries.iter().map(|entry| async move {
                let one = std::slice::from_ref(entry);
                watched_once(env, token, one).await.unwrap_or_else(|_| (vec![], one.to_vec()))
            }))
            .await;
            let mut items = vec![];
            let mut unreadable = vec![];
            for (found, failed) in parts {
                items.extend(found);
                unreadable.extend(failed);
            }
            (open_first(items), unreadable)
        }
    }
}

/// One account to read: its id, its name in Nook, its known login and its token.
pub struct Target {
    pub id: String,
    pub name: String,
    pub login: String,
    pub token: String,
}

/// Best-effort discovery of the organizations this account belongs to; a refused query never blocks the PR list.
async fn fetch_organizations(env: &Env, token: &str) -> Vec<String> {
    let bodies = organization_bodies();
    let answers = join_all(bodies.iter().map(|body| async move {
        match post_graphql(env, token, body).await {
            Ok(root) => parse_organizations(&root),
            Err(_) => vec![],
        }
    }))
    .await;
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for orgs in answers {
        for org in orgs {
            if seen.insert(org.to_ascii_lowercase()) {
                out.push(org);
            }
        }
    }
    out
}

async fn load_account(env: &Env, target: &Target, watching: &[String], include_organizations: bool) -> AccountPullRequests {
    let list_fut = async { parse_graphql(&post_graphql(env, &target.token, &graphql_body()).await?) };
    let orgs_fut = async {
        if include_organizations {
            fetch_organizations(env, &target.token).await
        } else {
            vec![]
        }
    };
    let (list, organizations) = futures_util::join!(list_fut, orgs_fut);
    match list {
        Ok((login, mine, reviews, issues)) => {
            let effective_login = if login.is_empty() { target.login.clone() } else { login };
            let entries = if include_organizations {
                let owner = (!effective_login.is_empty()).then_some(effective_login.as_str());
                including_organizations(&organizations, watching, owner)
            } else {
                watching.to_vec()
            };
            let (watched, raw_unreadable) = fetch_watched(env, &target.token, &entries).await;
            // Only typed entries are worth noting; an auto-discovered organization that cannot be searched stays quiet.
            let unreadable = raw_unreadable.into_iter().filter(|e| watching.iter().any(|w| w.eq_ignore_ascii_case(e))).collect();
            AccountPullRequests {
                id: target.id.clone(),
                name: target.name.clone(),
                login: effective_login,
                mine,
                reviews,
                issues,
                error: None,
                error_kind: None,
                watched,
                unreadable,
            }
        }
        Err(e) => AccountPullRequests {
            id: target.id.clone(),
            name: target.name.clone(),
            login: target.login.clone(),
            mine: vec![],
            reviews: vec![],
            issues: vec![],
            error: Some(e.message),
            error_kind: Some(e.kind),
            watched: vec![],
            unreadable: vec![],
        },
    }
}

/// All accounts at once, in the order given. One failing account does not hide the others.
pub async fn load(env: &Env, targets: &[Target], watching: &[String]) -> Vec<AccountPullRequests> {
    load_with_options(env, targets, watching, false).await
}

/// All accounts at once, optionally discovering and searching each account's member organizations as well.
pub async fn load_with_options(
    env: &Env,
    targets: &[Target],
    watching: &[String],
    include_organizations: bool,
) -> Vec<AccountPullRequests> {
    let loaded = join_all(targets.iter().map(|t| load_account(env, t, watching, include_organizations))).await;
    dedupe_watched(loaded)
}

/// Yours and your reviews stay where they are; a watched pull request only shows where nothing lists it yet, under the
/// first account that has it.
pub fn dedupe_watched(mut accounts: Vec<AccountPullRequests>) -> Vec<AccountPullRequests> {
    let mut seen: HashSet<String> = accounts.iter().flat_map(|a| a.mine.iter().chain(&a.reviews).map(PullRequestItem::id)).collect();
    for account in &mut accounts {
        account.watched.retain(|i| seen.insert(i.id()));
    }
    accounts
}

// One pull request in full

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum DetailState {
    Open,
    Draft,
    Merged,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CheckOutcome {
    Passing,
    Failing,
    Pending,
    Skipped,
}

/// One check run or commit status on the latest commit.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestCheck {
    pub name: String,
    pub outcome: CheckOutcome,
    /// The conclusion or state GitHub gave ("success", "failure", "in_progress"…), shown next to the name.
    pub detail: String,
    pub url: Option<String>,
    /// A check run (with GitHub's own status words in `detail`) rather than a commit status (with its own sentence).
    pub check_run: bool,
    /// Runs right now; a pending check that has not started yet is queued.
    pub running: bool,
    pub started: Option<DateTime<Utc>>,
    pub finished: Option<DateTime<Utc>>,
}

/// What a timeline entry is.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum EventKind {
    Comment,
    /// APPROVED, CHANGES_REQUESTED, COMMENTED or DISMISSED.
    Review {
        state: String,
    },
    LineComment {
        path: String,
        line: Option<i64>,
    },
    /// A commit on the branch; the body is its subject.
    Commit {
        sha: String,
    },
    /// One of `ACTIVITY_TYPES` ("labeled", "merged"…) with what it is about: a label, a login, the new title, a short
    /// sha or a reference.
    Activity {
        event: String,
        detail: String,
    },
}

/// One entry in the timeline: a review, a comment, a line comment, a commit, or something that happened.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestEvent {
    pub id: String,
    #[serde(flatten)]
    pub kind: EventKind,
    pub author: String,
    /// Markdown (see `github_markdown`).
    pub body: String,
    pub date: Option<DateTime<Utc>>,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestCommit {
    pub sha: String,
    pub message: String,
    pub author: String,
    pub date: Option<DateTime<Utc>>,
}

impl PullRequestCommit {
    pub fn subject(&self) -> String {
        self.message.lines().next().unwrap_or("").to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestFile {
    pub path: String,
    /// added, removed, modified, renamed, copied, changed or unchanged.
    pub status: String,
    pub additions: i64,
    pub deletions: i64,
    /// The unified diff. `None` for binary files and for diffs GitHub leaves out because they are too large.
    pub patch: Option<String>,
    pub previous_path: Option<String>,
}

pub const MERGE_METHODS: [&str; 3] = ["merge", "squash", "rebase"];

/// Everything the detail view shows about one pull request.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PullRequestDetail {
    pub repo: String,
    pub number: i64,
    pub title: String,
    /// Markdown (see `github_markdown`).
    pub body: String,
    pub url: Option<String>,
    pub author: String,
    pub state: DetailState,
    pub base_branch: String,
    pub head_branch: String,
    /// The commit the view shows. A merge is sent with it, so GitHub refuses when someone pushed in the meantime.
    pub head_sha: String,
    pub additions: i64,
    pub deletions: i64,
    pub changed_files: i64,
    pub created: Option<DateTime<Utc>>,
    pub updated: Option<DateTime<Utc>>,
    /// GitHub computes this lazily: `None` while it is still working it out.
    pub mergeable: Option<bool>,
    /// GitHub's `mergeable_state`: clean, unstable, blocked, behind, dirty, draft, has_hooks or unknown.
    pub merge_state: String,
    pub checks: Vec<PullRequestCheck>,
    pub events: Vec<PullRequestEvent>,
    pub commits: Vec<PullRequestCommit>,
    pub files: Vec<PullRequestFile>,
    /// The merge methods the repository allows, in GitHub's order.
    pub methods: Vec<String>,
    /// Whether the account may push to the repository, and so merge. `None` when GitHub did not say.
    pub can_push: Option<bool>,
    /// Your permission in the repository (GitHub's `viewerPermission`: ADMIN, MAINTAIN, WRITE, TRIAGE, READ).
    #[serde(default)]
    pub permission: Option<String>,
    /// Whether you may merge although branch protection blocks it (an admin bypass). `None` when GitHub did not say.
    #[serde(default)]
    pub can_bypass: Option<bool>,
    /// Auto-merge is on: it merges by itself once the requirements are met.
    #[serde(default)]
    pub auto_merge: bool,
    // Worked out by `finish`, for the view.
    pub is_open: bool,
    pub can_merge: bool,
    pub check_summary: Ci,
    /// Why it cannot be merged right now, or what GitHub warns about: a key the view words, `None` when all is well.
    pub merge_note: Option<String>,
}

impl PullRequestDetail {
    pub fn id(&self) -> String {
        format!("{}#{}", self.repo, self.number)
    }

    pub fn conflicted(&self) -> bool {
        self.mergeable == Some(false) || self.merge_state == "dirty"
    }

    /// The checks together: failing as soon as one fails, pending while one still runs.
    fn summary(&self) -> Ci {
        if self.checks.is_empty() {
            Ci::Unknown
        } else if self.checks.iter().any(|c| c.outcome == CheckOutcome::Failing) {
            Ci::Failing
        } else if self.checks.iter().any(|c| c.outcome == CheckOutcome::Pending) {
            Ci::Pending
        } else {
            Ci::Passing
        }
    }

    /// Branch protection holds the merge back and this account may not bypass it: it has to wait for reviews or checks.
    fn held_back(&self) -> bool {
        self.merge_state == "blocked" && self.can_bypass == Some(false)
    }

    /// The facts only GraphQL knows reliably (REST leaves `permissions` out for some tokens): your permission here, and
    /// whether branch protection lets you through.
    pub fn apply_viewer(&mut self, repository: &Value) {
        if let Some(permission) = repository["viewerPermission"].as_str() {
            self.permission = Some(permission.to_string());
            self.can_push = Some(matches!(permission, "ADMIN" | "MAINTAIN" | "WRITE"));
        }
        let pull = &repository["pullRequest"];
        if let Some(status) = pull["mergeStateStatus"].as_str().filter(|s| *s != "UNKNOWN") {
            self.merge_state = status.to_lowercase();
        }
        self.can_bypass = pull["viewerCanMergeAsAdmin"].as_bool();
        self.auto_merge = pull["autoMergeRequest"].is_object();
    }

    fn note(&self) -> Option<&'static str> {
        match self.state {
            DetailState::Merged => return Some("merged"),
            DetailState::Closed => return Some("closed"),
            DetailState::Draft => return Some("draft"),
            DetailState::Open => {}
        }
        if self.can_push == Some(false) {
            return Some("noAccess");
        }
        if self.conflicted() {
            return Some("conflict");
        }
        match self.merge_state.as_str() {
            "blocked" => return Some(if self.auto_merge { "auto" } else { "blocked" }),
            "behind" => return Some("behind"),
            "unstable" => return Some("unstable"),
            _ => {}
        }
        if self.mergeable.is_none() {
            return Some("checking");
        }
        (self.summary() == Ci::Failing).then_some("unstable")
    }

    /// Fills in what the view needs to decide. GitHub has the last word on a merge (branch protection, an admin
    /// bypass), so only what certainly fails holds the button back.
    pub fn finish(mut self) -> Self {
        self.is_open = matches!(self.state, DetailState::Open | DetailState::Draft);
        self.can_merge = self.state == DetailState::Open
            && !self.conflicted()
            && self.can_push != Some(false)
            && !self.held_back()
            && !self.methods.is_empty();
        self.check_summary = self.summary();
        self.merge_note = self.note().map(str::to_string);
        self
    }
}

fn login(user: &Value) -> String {
    user["login"].as_str().unwrap_or("?").to_string()
}

fn text(value: &Value) -> String {
    value.as_str().unwrap_or("").to_string()
}

/// The pull request itself, with the repository's merge methods and push right when the repository could be read.
pub fn parse_detail(pull: &Value, repository: Option<&Value>) -> Option<PullRequestDetail> {
    let number = int(&pull["number"])?;
    let base = &pull["base"];
    let head = &pull["head"];
    let repo = base["repo"]["full_name"].as_str().or_else(|| repository.and_then(|r| r["full_name"].as_str())).unwrap_or("").to_string();
    let merged = pull["merged"].as_bool() == Some(true) || pull["merged_at"].is_string();
    let state = if merged {
        DetailState::Merged
    } else if pull["state"].as_str() != Some("open") {
        DetailState::Closed
    } else if pull["draft"].as_bool() == Some(true) {
        DetailState::Draft
    } else {
        DetailState::Open
    };
    let (methods, can_push) = match repository {
        Some(r) => (merge_methods(r), r["permissions"]["push"].as_bool()),
        None => (MERGE_METHODS.iter().map(|m| m.to_string()).collect(), None),
    };
    Some(
        PullRequestDetail {
            repo,
            number,
            title: pull["title"].as_str().unwrap_or("Untitled").to_string(),
            body: github_markdown::markdown(pull["body"].as_str().unwrap_or("")),
            url: link(pull["html_url"].as_str()),
            author: login(&pull["user"]),
            state,
            base_branch: text(&base["ref"]),
            head_branch: text(&head["ref"]),
            head_sha: text(&head["sha"]),
            additions: int(&pull["additions"]).unwrap_or(0),
            deletions: int(&pull["deletions"]).unwrap_or(0),
            changed_files: int(&pull["changed_files"]).unwrap_or(0),
            created: date(&pull["created_at"]),
            updated: date(&pull["updated_at"]),
            mergeable: pull["mergeable"].as_bool(),
            merge_state: pull["mergeable_state"].as_str().unwrap_or("unknown").to_lowercase(),
            checks: vec![],
            events: vec![],
            commits: vec![],
            files: vec![],
            methods,
            can_push,
            permission: None,
            can_bypass: None,
            auto_merge: false,
            is_open: false,
            can_merge: false,
            check_summary: Ci::Unknown,
            merge_note: None,
        }
        .finish(),
    )
}

/// The methods the repository allows. GitHub only sends the `allow_*` fields to accounts with write access; a field
/// that is missing counts as allowed.
pub fn merge_methods(repository: &Value) -> Vec<String> {
    [("merge", "allow_merge_commit"), ("squash", "allow_squash_merge"), ("rebase", "allow_rebase_merge")]
        .into_iter()
        .filter(|(_, field)| repository[*field].as_bool().unwrap_or(true))
        .map(|(method, _)| method.to_string())
        .collect()
}

/// The repository's `methods` narrowed by the base branch's rules (`GET /repos/{repo}/rules/branches/{branch}`): every
/// `pull_request` rule with `allowed_merge_methods` must allow a method. A rule without that list allows all.
pub fn rule_methods(methods: Vec<String>, rules: &Value) -> Vec<String> {
    let allowed: Vec<Vec<&str>> = list(rules)
        .iter()
        .filter(|rule| rule["type"].as_str() == Some("pull_request"))
        .filter_map(|rule| rule["parameters"]["allowed_merge_methods"].as_array())
        .map(|methods| methods.iter().filter_map(Value::as_str).collect())
        .collect();
    methods.into_iter().filter(|method| allowed.iter().all(|a| a.contains(&method.as_str()))).collect()
}

/// The path of the rules GitHub applies to `branch`, under the repository's address.
fn rules_path(branch: &str) -> String {
    const BRANCH: &percent_encoding::AsciiSet = &percent_encoding::NON_ALPHANUMERIC.remove(b'/').remove(b'-').remove(b'.').remove(b'_');
    format!("/rules/branches/{}", percent_encoding::utf8_percent_encode(branch, BRANCH))
}

/// The merge methods an open pull request can use: the repository's settings narrowed by its base branch's rulesets.
/// GitHub refuses the others with 405 ("Merge commits are not allowed"). None when the pull request could not be read.
pub async fn allowed_methods(env: &Env, token: &str, repo: &str, number: i64) -> Option<Vec<String>> {
    let base = format!("{}/repos/{repo}", api());
    let headers = super::github::headers(token);
    let pull = env.http.json("GET", &format!("{base}/pulls/{number}"), &headers, None, "GitHub").await.ok()?;
    let repository = env.http.json("GET", &base, &headers, None, "GitHub").await.ok().filter(Value::is_object);
    let detail = parse_detail(&pull, repository.as_ref())?;
    let rules = env.http.json("GET", &format!("{base}{}", rules_path(&detail.base_branch)), &headers, None, "GitHub").await;
    Some(rule_methods(detail.methods, &rules.unwrap_or(Value::Null)))
}

/// Check runs (GitHub Actions and apps) and the older commit statuses in one list: failing first, then running.
pub fn parse_checks(runs: &[Value], statuses: &[Value]) -> Vec<PullRequestCheck> {
    let bad = ["failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"];
    let mut result: Vec<PullRequestCheck> = runs
        .iter()
        .map(|run| {
            let status = run["status"].as_str().unwrap_or("");
            let conclusion = run["conclusion"].as_str().unwrap_or("");
            let outcome = if status != "completed" {
                CheckOutcome::Pending
            } else if bad.contains(&conclusion) {
                CheckOutcome::Failing
            } else if ["skipped", "neutral"].contains(&conclusion) {
                CheckOutcome::Skipped
            } else {
                CheckOutcome::Passing
            };
            PullRequestCheck {
                name: run["name"].as_str().unwrap_or("?").to_string(),
                outcome,
                detail: if status == "completed" { conclusion } else { status }.to_string(),
                url: link(run["html_url"].as_str().or(run["details_url"].as_str())),
                check_run: true,
                running: status == "in_progress",
                started: date(&run["started_at"]),
                finished: if status == "completed" { date(&run["completed_at"]) } else { None },
            }
        })
        .collect();
    // The combined status lists every context once, with its latest state.
    for status in statuses {
        let state = status["state"].as_str().unwrap_or("");
        let outcome = match state {
            "success" => CheckOutcome::Passing,
            "pending" => CheckOutcome::Pending,
            _ => CheckOutcome::Failing,
        };
        let description = status["description"].as_str().unwrap_or("");
        result.push(PullRequestCheck {
            name: status["context"].as_str().unwrap_or("?").to_string(),
            outcome,
            detail: if description.is_empty() { state } else { description }.to_string(),
            url: link(status["target_url"].as_str()),
            check_run: false,
            running: false,
            started: None,
            finished: None,
        });
    }
    let rank = |c: &PullRequestCheck| match c.outcome {
        CheckOutcome::Failing => 0,
        CheckOutcome::Pending => 1,
        CheckOutcome::Passing => 2,
        CheckOutcome::Skipped => 3,
    };
    // A stable sort keeps GitHub's order within each outcome.
    result.sort_by_key(rank);
    result
}

/// The timeline events Nook shows, by GitHub's name. Comments, reviews and commits come from their own lists, which
/// carry more; subscriptions and mentions say nothing about the pull request itself.
pub const ACTIVITY_TYPES: [&str; 23] = [
    "labeled",
    "unlabeled",
    "assigned",
    "unassigned",
    "review_requested",
    "review_request_removed",
    "renamed",
    "head_ref_force_pushed",
    "head_ref_deleted",
    "head_ref_restored",
    "base_ref_changed",
    "merged",
    "closed",
    "reopened",
    "ready_for_review",
    "convert_to_draft",
    "cross-referenced",
    "referenced",
    "milestoned",
    "demilestoned",
    "auto_merge_enabled",
    "auto_merge_disabled",
    "review_dismissed",
];

/// What a timeline event is about, as shown after its sentence.
pub fn activity_detail(event: &str, item: &Value) -> String {
    let field = |key: &str, name: &str| item[key][name].as_str().map(str::to_string);
    match event {
        "labeled" | "unlabeled" => field("label", "name").unwrap_or_default(),
        "assigned" | "unassigned" => field("assignee", "login").map(|l| format!("@{l}")).unwrap_or_default(),
        "review_requested" | "review_request_removed" => {
            field("requested_reviewer", "login").map(|l| format!("@{l}")).or_else(|| field("requested_team", "name")).unwrap_or_default()
        }
        "renamed" => field("rename", "to").unwrap_or_default(),
        "merged" | "referenced" => item["commit_id"].as_str().map(|s| s.chars().take(7).collect()).unwrap_or_default(),
        "milestoned" | "demilestoned" => field("milestone", "title").unwrap_or_default(),
        "cross-referenced" => {
            let issue = &item["source"]["issue"];
            let repo = issue["repository"]["full_name"].as_str().unwrap_or("");
            let number = int(&issue["number"]).map(|n| format!("#{n}")).unwrap_or_default();
            let title = issue["title"].as_str().map(|t| format!(" {t}")).unwrap_or_default();
            format!("{repo}{number}{title}")
        }
        _ => String::new(),
    }
}

/// The whole history as one timeline, oldest first: reviews, comments, line comments, commits, and the events of
/// `/issues/{number}/timeline`. Pending reviews (not sent yet) and empty "commented" reviews (the wrapper of line
/// comments) are left out.
pub fn parse_events(
    reviews: &[Value],
    comments: &[Value],
    line_comments: &[Value],
    timeline: &[Value],
    commits: &[PullRequestCommit],
) -> Vec<PullRequestEvent> {
    let mut result = vec![];
    let id = |prefix: &str, item: &Value, fallback: usize| {
        format!("{prefix}-{}", int(&item["id"]).map(|i| i.to_string()).unwrap_or_else(|| format!("#{fallback}")))
    };
    for commit in commits {
        result.push(PullRequestEvent {
            id: format!("commit-{}", commit.sha),
            kind: EventKind::Commit { sha: commit.sha.clone() },
            author: commit.author.clone(),
            body: commit.subject(),
            date: commit.date,
            url: None,
        });
    }
    for (index, item) in timeline.iter().enumerate() {
        let Some(event) = item["event"].as_str().filter(|e| ACTIVITY_TYPES.contains(e)) else { continue };
        result.push(PullRequestEvent {
            id: id("timeline", item, index),
            kind: EventKind::Activity { event: event.to_string(), detail: activity_detail(event, item) },
            author: login(&item["actor"]),
            body: String::new(),
            date: date(&item["created_at"]),
            url: None,
        });
    }
    for review in reviews {
        let state = review["state"].as_str().unwrap_or("").to_uppercase();
        let body = github_markdown::markdown(review["body"].as_str().unwrap_or(""));
        if state == "PENDING" || (state == "COMMENTED" && body.is_empty()) {
            continue;
        }
        result.push(PullRequestEvent {
            id: id("review", review, result.len()),
            kind: EventKind::Review { state },
            author: login(&review["user"]),
            body,
            date: date(&review["submitted_at"]),
            url: link(review["html_url"].as_str()),
        });
    }
    for comment in comments {
        result.push(PullRequestEvent {
            id: id("comment", comment, result.len()),
            kind: EventKind::Comment,
            author: login(&comment["user"]),
            body: github_markdown::markdown(comment["body"].as_str().unwrap_or("")),
            date: date(&comment["created_at"]),
            url: link(comment["html_url"].as_str()),
        });
    }
    for comment in line_comments {
        result.push(PullRequestEvent {
            id: id("line", comment, result.len()),
            kind: EventKind::LineComment {
                path: text(&comment["path"]),
                line: int(&comment["line"]).or_else(|| int(&comment["original_line"])),
            },
            author: login(&comment["user"]),
            body: github_markdown::markdown(comment["body"].as_str().unwrap_or("")),
            date: date(&comment["created_at"]),
            url: link(comment["html_url"].as_str()),
        });
    }
    // Oldest first; an event without a date goes first, and the sort is stable.
    result.sort_by_key(|e| e.date);
    result
}

pub fn parse_commits(items: &[Value]) -> Vec<PullRequestCommit> {
    items
        .iter()
        .filter_map(|item| {
            let sha = item["sha"].as_str()?.to_string();
            let commit = &item["commit"];
            let account = login(&item["author"]);
            Some(PullRequestCommit {
                sha,
                message: text(&commit["message"]),
                author: if account != "?" { account } else { commit["author"]["name"].as_str().unwrap_or("?").to_string() },
                date: date(&commit["author"]["date"]),
            })
        })
        .collect()
}

pub fn parse_files(items: &[Value]) -> Vec<PullRequestFile> {
    items
        .iter()
        .filter_map(|item| {
            Some(PullRequestFile {
                path: item["filename"].as_str()?.to_string(),
                status: item["status"].as_str().unwrap_or("modified").to_string(),
                additions: int(&item["additions"]).unwrap_or(0),
                deletions: int(&item["deletions"]).unwrap_or(0),
                patch: item["patch"].as_str().map(str::to_string),
                previous_path: item["previous_filename"].as_str().map(str::to_string),
            })
        })
        .collect()
}

/// A review with comments on lines (`POST /repos/{repo}/pulls/{number}/reviews`), at `commit`, the head that was read:
/// what the phone sends through the companion. `comments` are in GitHub's shape (`companion::pull_digest`). Only after
/// the user's own tap; the caller writes it to the action log.
#[allow(clippy::too_many_arguments)]
pub async fn review_with_comments(
    env: &Env,
    token: &str,
    repo: &str,
    number: i64,
    event: &str,
    body: &str,
    commit: &str,
    comments: Vec<Value>,
) -> CResult<()> {
    let mut payload = json!({"event": event, "commit_id": commit, "comments": comments});
    if !body.is_empty() {
        payload["body"] = json!(body);
    }
    let url = format!("{}/repos/{repo}/pulls/{number}/reviews", api());
    env.http.json("POST", &url, &super::github::headers(token), Some(&payload), "GitHub").await.map(|_| ())
}

/// The pull requests of a branch, open and closed (`GET /repos/{repo}/pulls?head=owner:branch`), as GitHub lists them.
pub async fn branch_pulls(env: &Env, token: &str, repo: &str, branch: &str) -> CResult<Vec<Value>> {
    let owner = repo.split('/').next().unwrap_or_default();
    let head: String = url::form_urlencoded::byte_serialize(format!("{owner}:{branch}").as_bytes()).collect();
    let url = format!("{}/repos/{repo}/pulls?state=all&per_page=20&head={head}", api());
    let found = env.http.json("GET", &url, &super::github::headers(token), None, "GitHub").await?;
    Ok(list(&found).to_vec())
}

/// The body of `PUT /repos/{repo}/pulls/{number}/merge`. With `sha`, GitHub only merges that exact head.
pub fn merge_body(method: &str, sha: Option<&str>) -> Value {
    let mut body = json!({"merge_method": method});
    if let Some(sha) = sha.filter(|s| !s.is_empty()) {
        body["sha"] = json!(sha);
    }
    body
}

/// GitHub's refusal of a merge, in words: its own message, with the reason for the common statuses.
pub fn merge_error(status: u16, object: &Value) -> ConnectorError {
    let message = object["message"].as_str().map(str::trim).unwrap_or("");
    let with = |text: &str| if message.is_empty() { text.to_string() } else { format!("{text} {message}") };
    match status {
        401 => ConnectorError::kind(
            "GitHub weigerde de verbinding (401). Koppel opnieuw bij Instellingen › Accounts & koppelingen.",
            ErrorKind::Auth,
        ),
        403 => ConnectorError::new(with("GitHub stond de merge niet toe (403).")),
        404 => ConnectorError::new("GitHub kon de pull request niet vinden, of dit account heeft er geen toegang toe (404)."),
        405 => ConnectorError::new(with("GitHub kan deze pull request niet mergen (405).")),
        409 => ConnectorError::new("De branch is veranderd sinds je hem opende (409). Bekijk de nieuwe commits en probeer het opnieuw."),
        422 => ConnectorError::new(with("GitHub weigerde de merge (422).")),
        _ if message.is_empty() => ConnectorError::new(format!("GitHub gaf een fout ({status}).")),
        _ => ConnectorError::new(format!("GitHub: {message}")),
    }
}

/// Reads one pull request completely, with the token of the account it was listed under. Only the pull request itself
/// must load; a part that fails (no access to checks, say) stays empty instead of hiding the rest.
/// Your permission in the repository and what branch protection means for you on this pull request; `None` when GraphQL
/// would not say (the REST answer then stands).
async fn viewer_facts(env: &Env, token: &str, repo: &str, number: i64) -> Option<Value> {
    let (owner, name) = repo.split_once('/')?;
    let body = json!({"query": "query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    viewerPermission
    pullRequest(number: $number) { mergeStateStatus viewerCanMergeAsAdmin autoMergeRequest { enabledAt } }
  }
}", "variables": {"owner": owner, "name": name, "number": number}});
    let root = post_graphql(env, token, &body).await.ok()?;
    Some(root["data"]["repository"].clone()).filter(Value::is_object)
}

/// Sends `PUT /repos/{repo}/pulls/{number}/merge` and turns GitHub's refusal into a `ConnectorError`.
pub async fn merge_pull(env: &Env, token: &str, repo: &str, number: i64, method: &str, sha: Option<&str>) -> CResult<Value> {
    let body = merge_body(method, sha);
    let url = format!("{}/repos/{repo}/pulls/{number}/merge", api());
    let (status, bytes) = env.http.send("PUT", &url, &super::github::headers(token), Some(&body), "GitHub").await?;
    let result: Value = serde_json::from_slice(&bytes).unwrap_or(json!({}));
    if !(200..300).contains(&status) || result["merged"] == json!(false) {
        return Err(merge_error(status, &result));
    }
    Ok(result)
}

/// Only what deciding on a merge needs: the pull request, the repository's merge methods and access, and the checks of
/// its head. Much lighter than `load_detail`, for merging several pull requests at once.
pub async fn load_for_merge(env: &Env, token: &str, repo: &str, number: i64) -> CResult<PullRequestDetail> {
    let base = format!("{}/repos/{repo}", api());
    let headers = super::github::headers(token);
    let get = |path: String| {
        let url = format!("{base}{path}");
        let headers = headers.clone();
        async move { env.http.json("GET", &url, &headers, None, "GitHub").await }
    };
    let pull = get(format!("/pulls/{number}")).await?;
    let (repository, viewer) = futures_util::join!(get(String::new()), viewer_facts(env, token, repo, number));
    let repository = repository.ok().filter(Value::is_object);
    let mut detail =
        parse_detail(&pull, repository.as_ref()).ok_or_else(|| ConnectorError::new("GitHub returned an unexpected response."))?;
    if let Some(facts) = &viewer {
        detail.apply_viewer(facts);
    }
    if detail.state == DetailState::Open && !detail.base_branch.is_empty() {
        let rules = get(rules_path(&detail.base_branch)).await.unwrap_or(Value::Null);
        detail.methods = rule_methods(std::mem::take(&mut detail.methods), &rules);
    }
    if detail.state == DetailState::Open && !detail.head_sha.is_empty() {
        let sha = detail.head_sha.clone();
        let (runs, status) =
            futures_util::join!(get(format!("/commits/{sha}/check-runs?per_page=100")), get(format!("/commits/{sha}/status?per_page=100")));
        let runs = runs.unwrap_or(Value::Null);
        let status = status.unwrap_or(Value::Null);
        detail.checks = parse_checks(list(&runs["check_runs"]), list(&status["statuses"]));
    }
    Ok(detail.finish())
}

pub async fn load_detail(env: &Env, token: &str, repo: &str, number: i64) -> CResult<PullRequestDetail> {
    let base = format!("{}/repos/{repo}", api());
    let headers = super::github::headers(token);
    let get = move |path: String| {
        let url = format!("{base}{path}");
        let headers = headers.clone();
        async move { env.http.json("GET", &url, &headers, None, "GitHub").await }
    };
    let get = &get;
    // Every page of a list (100 per page), up to `pages` pages.
    let all = move |path: String, pages: usize| async move {
        let mut result = vec![];
        for page in 1..=pages {
            let separator = if path.contains('?') { '&' } else { '?' };
            let chunk = get(format!("{path}{separator}per_page=100&page={page}")).await.unwrap_or(Value::Null);
            let chunk = list(&chunk).to_vec();
            let full = chunk.len() >= 100;
            result.extend(chunk);
            if !full {
                break;
            }
        }
        result
    };
    let pull = get(format!("/pulls/{number}")).await?;
    let (repository, reviews, comments, line_comments, commits, files, timeline) = futures_util::join!(
        get(String::new()),
        all(format!("/pulls/{number}/reviews"), 3),
        all(format!("/issues/{number}/comments"), 3),
        all(format!("/pulls/{number}/comments"), 3),
        all(format!("/pulls/{number}/commits"), 3),
        all(format!("/pulls/{number}/files"), 30),
        all(format!("/issues/{number}/timeline"), 5),
    );
    let repository = repository.ok().filter(Value::is_object);
    let viewer = viewer_facts(env, token, repo, number).await;
    let mut detail = parse_detail(&pull, repository.as_ref()).ok_or_else(|| ConnectorError::new("GitHub gaf een onverwacht antwoord."))?;
    if let Some(facts) = &viewer {
        detail.apply_viewer(facts);
    }
    // A ruleset can allow fewer merge methods than the repository's own settings.
    if detail.state == DetailState::Open && !detail.base_branch.is_empty() {
        let rules = get(rules_path(&detail.base_branch)).await.unwrap_or(Value::Null);
        detail.methods = rule_methods(std::mem::take(&mut detail.methods), &rules);
    }
    if !detail.head_sha.is_empty() {
        let sha = detail.head_sha.clone();
        let (runs, status) =
            futures_util::join!(get(format!("/commits/{sha}/check-runs?per_page=100")), get(format!("/commits/{sha}/status?per_page=100")));
        let runs = runs.unwrap_or(Value::Null);
        let status = status.unwrap_or(Value::Null);
        detail.checks = parse_checks(list(&runs["check_runs"]), list(&status["statuses"]));
    }
    detail.commits = parse_commits(&commits);
    detail.events = parse_events(&reviews, &comments, &line_comments, &timeline, &detail.commits);
    detail.files = parse_files(&files);
    Ok(detail.finish())
}

/// One step of a GitHub Actions job.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CiStep {
    pub number: i64,
    pub name: String,
    pub outcome: CheckOutcome,
    pub started: Option<DateTime<Utc>>,
    pub finished: Option<DateTime<Utc>>,
    /// Runs right now (a pending step that has not started yet waits).
    pub running: bool,
}

/// What a check shows when you open it in Nook (`CILog` on the Mac): the steps of its job and, once GitHub has it, the
/// end of the log.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CiLog {
    pub steps: Vec<CiStep>,
    /// The end of the log, cleaned up for reading; None while GitHub has none yet (a job that still runs).
    pub text: Option<String>,
    /// Lines left out at the top because the log was longer than Nook shows.
    pub omitted_lines: usize,
    /// When the job started and finished, for its clock; None while it waits or runs.
    pub started: Option<DateTime<Utc>>,
    pub finished: Option<DateTime<Utc>>,
}

/// The lines of a log Nook shows: the end, where a failure is.
pub const LOG_LINES: usize = 2_000;

/// The job id of a GitHub Actions check ("…/actions/runs/123/job/456" → 456); None for a check from another app.
pub fn job_id(url: &str) -> Option<i64> {
    let url = url::Url::parse(url).ok()?;
    if !url.host_str().is_some_and(|h| h == "github.com" || h.ends_with(".github.com")) {
        return None;
    }
    let parts: Vec<&str> = url.path_segments()?.collect();
    let index = parts.iter().position(|p| *p == "job")?;
    if !parts.contains(&"actions") {
        return None;
    }
    parts.get(index + 1)?.parse().ok()
}

/// The steps of `GET /actions/jobs/{id}`, in order.
pub fn parse_steps(job: &Value) -> Vec<CiStep> {
    list(&job["steps"])
        .iter()
        .map(|step| {
            let status = step["status"].as_str().unwrap_or("");
            let conclusion = step["conclusion"].as_str().unwrap_or("");
            let outcome = if status != "completed" {
                CheckOutcome::Pending
            } else if ["failure", "timed_out", "cancelled"].contains(&conclusion) {
                CheckOutcome::Failing
            } else if ["skipped", "neutral"].contains(&conclusion) {
                CheckOutcome::Skipped
            } else {
                CheckOutcome::Passing
            };
            CiStep {
                number: step["number"].as_i64().unwrap_or(0),
                name: step["name"].as_str().unwrap_or("?").to_string(),
                outcome,
                started: date(&step["started_at"]),
                finished: if status == "completed" { date(&step["completed_at"]) } else { None },
                running: status == "in_progress",
            }
        })
        .collect()
}

/// A raw job log as people read it: without the timestamp GitHub puts before every line and without terminal colour
/// codes, and only its last `limit` lines.
pub fn clean_log(raw: &str, limit: usize) -> (String, usize) {
    let raw = raw.replace("\r\n", "\n");
    let mut lines: Vec<&str> = raw.split('\n').collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    let omitted = lines.len().saturating_sub(limit);
    let shown: Vec<String> = lines[omitted..].iter().map(|line| strip_ansi(strip_timestamp(line))).collect();
    (shown.join("\n"), omitted)
}

/// "2026-10-20T12:00:01.1234567Z Run cargo test" → "Run cargo test".
fn strip_timestamp(line: &str) -> &str {
    let body = line.strip_prefix('\u{FEFF}').unwrap_or(line);
    let Some((stamp, rest)) = body.split_once(' ') else { return body };
    let stamped = stamp.len() >= 20
        && stamp.ends_with('Z')
        && stamp.as_bytes().get(10) == Some(&b'T')
        && stamp.as_bytes()[..4].iter().all(u8::is_ascii_digit);
    if stamped {
        rest
    } else {
        body
    }
}

/// Removes ESC [ … letter sequences (colours, cursor moves).
fn strip_ansi(line: &str) -> String {
    let mut result = String::with_capacity(line.len());
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        if c != '\u{1B}' {
            result.push(c);
            continue;
        }
        if chars.next() != Some('[') {
            continue;
        }
        for code in chars.by_ref() {
            if code.is_alphabetic() {
                break;
            }
        }
    }
    result
}

/// The steps of a job and, once GitHub has it (a running job has none yet), the end of its log. GitHub answers the log
/// request with a redirect to a short-lived download link; the client does not send the token along to that other host.
pub async fn load_ci_log(env: &Env, token: &str, repo: &str, job: i64) -> CResult<CiLog> {
    let base = format!("{}/repos/{repo}/actions/jobs/{job}", api());
    let headers = super::github::headers(token);
    let job = env.http.get(&base, &headers, "GitHub").await?;
    let mut log = CiLog {
        steps: parse_steps(&job),
        text: None,
        omitted_lines: 0,
        started: date(&job["started_at"]),
        finished: if job["status"].as_str() == Some("completed") { date(&job["completed_at"]) } else { None },
    };
    if let Ok((status, bytes)) = env.http.send("GET", &format!("{base}/logs"), &headers, None, "GitHub").await {
        if (200..300).contains(&status) {
            let (text, omitted) = clean_log(&String::from_utf8_lossy(&bytes), LOG_LINES);
            log.text = Some(text);
            log.omitted_lines = omitted;
        }
    }
    Ok(log)
}

// MARK: GraphQL pull request snapshot (`GitHubPullRequestSnapshotQuery`, AG-135)

/// Maximum pull requests per batched GraphQL snapshot query.
pub const SNAPSHOT_BATCH_LIMIT: usize = 20;

const SNAPSHOT_FRAGMENT: &str = "fragment nookSnapshot on PullRequest {
  title url state merged isDraft mergeable mergeStateStatus baseRefName headRefName headRefOid
  autoMergeRequest { enabledAt }
  commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
    __typename
    ... on CheckRun { name status conclusion startedAt databaseId }
    ... on StatusContext { context state }
  } } } } } }
  reviews(last: 100) { nodes { databaseId state body author { __typename login } } }
  comments(last: 100) { nodes { databaseId body createdAt author { __typename login } } }
  reviewThreads(last: 50) { nodes { path comments(last: 20) { nodes { databaseId body createdAt author { __typename login } } } } }
}";

/// GraphQL request body for a single pull request snapshot; `None` when `repo` is not `owner/name`.
pub fn snapshot_query_body(repo: &str, number: i64) -> Option<Value> {
    let (owner, name) = repo.split_once('/')?;
    if owner.is_empty() || name.is_empty() {
        return None;
    }
    let query = format!(
        "query NookPullRequestSnapshot($owner: String!, $name: String!, $number: Int!) {{\n  repository(owner: $owner, name: $name) {{ pullRequest(number: $number) {{ ...nookSnapshot }} }}\n}}\n{SNAPSHOT_FRAGMENT}"
    );
    Some(json!({ "query": query, "variables": { "owner": owner, "name": name, "number": number } }))
}

/// GraphQL request body reading up to `SNAPSHOT_BATCH_LIMIT` pull requests in one request under aliases `p0`, `p1`, …
pub fn snapshot_batch_body(items: &[(&str, i64)]) -> Option<Value> {
    let mut declarations = Vec::new();
    let mut fields = Vec::new();
    let mut variables = serde_json::Map::new();
    for (index, (repo, number)) in items.iter().take(SNAPSHOT_BATCH_LIMIT).enumerate() {
        let Some((owner, name)) = repo.split_once('/').filter(|(o, n)| !o.is_empty() && !n.is_empty()) else {
            continue;
        };
        declarations.push(format!("$o{index}: String!, $n{index}: String!, $k{index}: Int!"));
        fields.push(format!(
            "  p{index}: repository(owner: $o{index}, name: $n{index}) {{ pullRequest(number: $k{index}) {{ ...nookSnapshot }} }}"
        ));
        variables.insert(format!("o{index}"), json!(owner));
        variables.insert(format!("n{index}"), json!(name));
        variables.insert(format!("k{index}"), json!(number));
    }
    if fields.is_empty() {
        return None;
    }
    let query = format!("query NookPullRequestSnapshots({}) {{\n{}\n}}\n{SNAPSHOT_FRAGMENT}", declarations.join(", "), fields.join("\n"));
    Some(json!({ "query": query, "variables": variables }))
}

/// Keeps only the newest run of each CheckRun by `(startedAt, databaseId)`, preserving all StatusContexts.
pub fn latest_check_runs(contexts: &[Value]) -> Vec<Value> {
    fn order(run: &Value) -> (&str, i64) {
        (run["startedAt"].as_str().unwrap_or(""), int(&run["databaseId"]).unwrap_or(0))
    }
    let mut newest: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    let mut result: Vec<Value> = Vec::new();
    for context in contexts {
        if context["__typename"].as_str() != Some("CheckRun") {
            result.push(context.clone());
            continue;
        }
        let name = context["name"].as_str().unwrap_or("?").to_string();
        if let Some(&idx) = newest.get(&name) {
            if order(context) > order(&result[idx]) {
                result[idx] = context.clone();
            }
        } else {
            newest.insert(name, result.len());
            result.push(context.clone());
        }
    }
    result
}

fn graphql_author(item: &Value) -> String {
    let who = &item["author"];
    let Some(login) = who["login"].as_str() else { return "?".to_string() };
    if who["__typename"].as_str() == Some("Bot") && !login.ends_with("[bot]") {
        format!("{login}[bot]")
    } else {
        login.to_string()
    }
}

/// Parses one GraphQL `PullRequest` node into [`crate::workspace::bridge::PullRequestSnapshot`].
pub fn parse_graphql_snapshot_node(
    pull: &Value,
    repo: &str,
    number: i64,
    fallback_url: &str,
) -> Option<crate::workspace::bridge::PullRequestSnapshot> {
    if !pull.is_object() {
        return None;
    }
    let merged = pull["merged"].as_bool().unwrap_or(false);
    let draft = pull["isDraft"].as_bool().unwrap_or(false);
    let state = if merged {
        "merged"
    } else if pull["state"].as_str() == Some("OPEN") {
        if draft {
            "draft"
        } else {
            "open"
        }
    } else {
        "closed"
    }
    .to_string();

    let contexts_raw =
        list(&pull["commits"]["nodes"]).last().map(|c| list(&c["commit"]["statusCheckRollup"]["contexts"]["nodes"])).unwrap_or(&[]);
    let checks: Vec<crate::workspace::bridge::PrCheckSummary> = latest_check_runs(contexts_raw)
        .into_iter()
        .map(|ctx| {
            if ctx["__typename"].as_str() == Some("StatusContext") {
                let name = ctx["context"].as_str().unwrap_or("?").to_string();
                let st = ctx["state"].as_str().unwrap_or("").to_ascii_uppercase();
                let outcome = match st.as_str() {
                    "FAILURE" | "ERROR" => "failing",
                    "PENDING" | "EXPECTED" => "pending",
                    "SUCCESS" => "passing",
                    _ => "skipped",
                }
                .to_string();
                crate::workspace::bridge::PrCheckSummary { name, outcome, detail: String::new() }
            } else {
                let name = ctx["name"].as_str().unwrap_or("?").to_string();
                let status = ctx["status"].as_str().unwrap_or("").to_ascii_uppercase();
                let conclusion = ctx["conclusion"].as_str().unwrap_or("").to_ascii_uppercase();
                let outcome = if status != "COMPLETED" {
                    "pending"
                } else if matches!(conclusion.as_str(), "FAILURE" | "TIMED_OUT" | "CANCELLED" | "ACTION_REQUIRED" | "STARTUP_FAILURE") {
                    "failing"
                } else if matches!(conclusion.as_str(), "SKIPPED" | "NEUTRAL") {
                    "skipped"
                } else {
                    "passing"
                }
                .to_string();
                crate::workspace::bridge::PrCheckSummary { name, outcome, detail: conclusion.to_ascii_lowercase() }
            }
        })
        .collect();

    let reviews: Vec<crate::workspace::bridge::PrReviewSummary> = list(&pull["reviews"]["nodes"])
        .iter()
        .enumerate()
        .filter(|(_, r)| r["state"].as_str() != Some("PENDING"))
        .map(|(i, r)| crate::workspace::bridge::PrReviewSummary {
            id: format!("review-{}", int(&r["databaseId"]).map(|n| n.to_string()).unwrap_or_else(|| format!("#{i}"))),
            author: graphql_author(r),
            state: r["state"].as_str().unwrap_or("").to_string(),
            body: r["body"].as_str().unwrap_or("").to_string(),
        })
        .collect();

    let mut dated: Vec<(String, usize, String)> = Vec::new();
    for (i, c) in list(&pull["comments"]["nodes"]).iter().enumerate() {
        let id = format!("comment-{}", int(&c["databaseId"]).map(|n| n.to_string()).unwrap_or_else(|| format!("#{i}")));
        dated.push((c["createdAt"].as_str().unwrap_or("").to_string(), dated.len(), id));
    }
    for thread in list(&pull["reviewThreads"]["nodes"]) {
        for (i, c) in list(&thread["comments"]["nodes"]).iter().enumerate() {
            let id = format!("line-{}", int(&c["databaseId"]).map(|n| n.to_string()).unwrap_or_else(|| format!("#{i}")));
            dated.push((c["createdAt"].as_str().unwrap_or("").to_string(), dated.len(), id));
        }
    }
    dated.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)));
    let comment_ids: Vec<String> = dated.into_iter().map(|(_, _, id)| id).collect();

    let mergeable = pull["mergeable"].as_str().unwrap_or("UNKNOWN").to_ascii_uppercase();
    let merge_state = pull["mergeStateStatus"].as_str().unwrap_or("UNKNOWN").to_ascii_lowercase();
    let conflicted = mergeable == "CONFLICTING" || merge_state == "dirty";

    Some(crate::workspace::bridge::PullRequestSnapshot {
        repo: repo.to_string(),
        number,
        title: pull["title"].as_str().unwrap_or("Untitled").to_string(),
        url: link(pull["url"].as_str()).unwrap_or_else(|| fallback_url.to_string()),
        state,
        head_branch: pull["headRefName"].as_str().unwrap_or("").to_string(),
        base_branch: pull["baseRefName"].as_str().unwrap_or("").to_string(),
        head_sha: pull["headRefOid"].as_str().unwrap_or("").to_string(),
        conflicted,
        merge_state,
        checks,
        reviews,
        comment_ids,
    })
}

/// Parses the response of [`snapshot_query_body`].
pub fn parse_graphql_snapshot(
    root: &Value,
    repo: &str,
    number: i64,
    fallback_url: &str,
) -> Option<crate::workspace::bridge::PullRequestSnapshot> {
    let pull = &root["data"]["repository"]["pullRequest"];
    parse_graphql_snapshot_node(pull, repo, number, fallback_url)
}

/// Parses the response of [`snapshot_batch_body`], returning one `Option<PullRequestSnapshot>` per requested item.
pub fn parse_graphql_snapshot_batch(
    root: &Value,
    items: &[(&str, i64, &str)],
) -> Vec<Option<crate::workspace::bridge::PullRequestSnapshot>> {
    let data = &root["data"];
    items
        .iter()
        .enumerate()
        .map(|(i, (repo, number, fallback_url))| {
            let pull = &data[format!("p{i}")]["pullRequest"];
            parse_graphql_snapshot_node(pull, repo, *number, fallback_url)
        })
        .collect()
}

/// Loads one GitHub pull request snapshot in a single GraphQL request.
pub async fn load_snapshot_graphql(
    env: &Env,
    token: &str,
    repo: &str,
    number: i64,
    fallback_url: &str,
) -> CResult<crate::workspace::bridge::PullRequestSnapshot> {
    let body = snapshot_query_body(repo, number).ok_or_else(|| ConnectorError::new("Repository must be owner/name."))?;
    let root = post_graphql(env, token, &body).await?;
    parse_graphql_snapshot(&root, repo, number, fallback_url)
        .ok_or_else(|| ConnectorError::new("GitHub returned no pull request snapshot."))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(repo: &str, number: i64, updated: &str, state: PullState) -> PullRequestItem {
        PullRequestItem {
            repo: repo.into(),
            number,
            title: "T".into(),
            url: None,
            draft: false,
            updated: date(&json!(updated)),
            author: "ada".into(),
            ci: Ci::Unknown,
            state,
            review: ReviewDecision::None,
            comments: 0,
            additions: 0,
            deletions: 0,
            conflicting: false,
        }
    }

    fn node(number: i64, repo: &str, state: &str, updated: &str) -> Value {
        json!({"number": number, "title": "T", "url": format!("https://github.com/{repo}/pull/{number}"), "isDraft": false,
               "updatedAt": updated, "state": state, "author": {"login": "ada"}, "repository": {"nameWithOwner": repo},
               "reviewDecision": "APPROVED", "mergeable": "CONFLICTING", "additions": 12, "deletions": 3, "comments": {"totalCount": 4},
               "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]}})
    }

    #[test]
    fn watch_entries_normalize() {
        assert_eq!(normalize_watch("acme").as_deref(), Some("acme"));
        assert_eq!(normalize_watch(" @acme ").as_deref(), Some("acme"));
        assert_eq!(normalize_watch("acme/web.git").as_deref(), Some("acme/web"));
        assert_eq!(normalize_watch("https://github.com/acme/web/pull/3").as_deref(), Some("acme/web"));
        assert_eq!(normalize_watch("github.com/acme").as_deref(), Some("acme"));
        assert_eq!(normalize_watch("-acme"), None);
        assert_eq!(normalize_watch("ac me"), None);
        assert_eq!(normalize_watch("acme/.."), None);
        assert_eq!(normalize_watch(""), None);
        assert_eq!(normalize_watch(&"a".repeat(40)), None);
    }

    #[test]
    fn watch_list_adds_without_duplicates_up_to_the_limit() {
        let list = add_watched("acme, Acme/Web acme/web nonsense!", &["ACME".to_string()]);
        assert_eq!(list, vec!["ACME", "Acme/Web"]);
        let full: Vec<String> = (0..WATCH_LIMIT).map(|i| format!("org{i}")).collect();
        assert_eq!(add_watched("extra", &full).len(), WATCH_LIMIT);
        assert_eq!(watch_search("acme/web", true), "is:pr is:closed archived:false repo:acme/web sort:updated-desc");
        assert_eq!(watch_search("acme", false), "is:pr is:open archived:false org:acme sort:updated-desc");
    }

    #[test]
    fn graphql_rows_states_and_errors() {
        assert_eq!(rollup(Some("SUCCESS")), Ci::Passing);
        assert_eq!(rollup(Some("ERROR")), Ci::Failing);
        assert_eq!(rollup(Some("EXPECTED")), Ci::Pending);
        assert_eq!(rollup(None), Ci::Unknown);
        assert_eq!(pull_state(Some("MERGED")), PullState::Merged);
        assert_eq!(pull_state(Some("CLOSED")), PullState::Closed);
        assert_eq!(pull_state(None), PullState::Open);
        assert_eq!(parse_graphql(&json!({"errors": [{"message": "Bad credentials"}]})).unwrap_err().message, "GitHub: Bad credentials");
        let body = graphql_body();
        assert!(body["query"].as_str().unwrap().contains("mineClosed: search"));
        assert!(body["query"].as_str().unwrap().contains("updatedAt state"));
        assert!(body["variables"]["reviewsClosed"].as_str().unwrap().contains("reviewed-by:@me -author:@me"));
        let root = json!({"data": {"viewer": {"login": "ada"},
            "mine": {"nodes": [node(1, "a/b", "OPEN", "2026-10-18T12:00:00Z")]},
            "mineClosed": {"nodes": [node(2, "a/b", "MERGED", "2026-10-19T12:00:00Z")]},
            "reviews": {"nodes": []}, "reviewsClosed": {"nodes": [node(3, "a/c", "CLOSED", "2026-10-17T12:00:00Z")]},
            "issues": {"nodes": [{"number": 9, "title": "Bug", "url": "https://github.com/a/b/issues/9", "updatedAt": "2026-10-18T12:00:00Z",
                "author": {"login": "bob"}, "repository": {"nameWithOwner": "a/b"}, "comments": {"totalCount": 2},
                "labels": {"nodes": [{"name": "bug"}]}}]}}});
        let (login, mine, reviews, issues) = parse_graphql(&root).unwrap();
        assert_eq!((issues[0].number, issues[0].comments, issues[0].labels.clone()), (9, 2, vec!["bug".to_string()]));
        assert_eq!((mine[0].review, mine[0].comments, mine[0].additions, mine[0].conflicting), (ReviewDecision::Approved, 4, 12, true));
        assert_eq!(login, "ada");
        assert_eq!(mine.iter().map(|i| (i.number, i.state)).collect::<Vec<_>>(), vec![(1, PullState::Open), (2, PullState::Merged)]);
        assert_eq!(mine[0].ci, Ci::Passing);
        assert_eq!(reviews[0].state, PullState::Closed);
    }

    #[test]
    fn watched_query_and_answer() {
        let entries = vec!["acme".to_string(), "acme/web".to_string(), "typo".to_string()];
        let body = watch_body(&entries);
        let query = body["query"].as_str().unwrap();
        assert!(query.starts_with("query NookWatchedPullRequests($w0: String!, $w0Closed: String!, $w1: String!"));
        assert!(query.contains("w1Closed: search(query: $w1Closed, type: ISSUE, first: 20)"));
        assert!(query.contains("fragment row on PullRequest"));
        assert_eq!(body["variables"]["w1"], "is:pr is:open archived:false repo:acme/web sort:updated-desc");
        let root = json!({"data": {
            "w0": {"nodes": [node(1, "acme/api", "OPEN", "2026-10-17T12:00:00Z"), node(2, "acme/web", "OPEN", "2026-10-19T12:00:00Z")]},
            "w0Closed": {"nodes": [node(3, "acme/api", "MERGED", "2026-10-20T12:00:00Z")]},
            "w1": {"nodes": [node(2, "acme/web", "OPEN", "2026-10-19T12:00:00Z")]}, "w1Closed": {"nodes": []},
            "w2": null, "w2Closed": null}, "errors": [{"message": "Could not resolve"}]});
        let (items, unreadable) = parse_watched(&root, &entries).unwrap();
        assert_eq!(items.iter().map(|i| i.number).collect::<Vec<_>>(), vec![2, 1, 3]);
        assert_eq!(unreadable, vec!["typo"]);
        assert!(parse_watched(&json!({"data": null, "errors": [{"message": "x"}]}), &entries).is_err());
    }

    #[test]
    fn a_watched_pull_request_shows_once() {
        let account = |id: &str, mine: Vec<PullRequestItem>, watched: Vec<PullRequestItem>| AccountPullRequests {
            id: id.into(),
            name: id.into(),
            login: id.into(),
            mine,
            reviews: vec![],
            issues: vec![],
            error: None,
            error_kind: None,
            watched,
            unreadable: vec![],
        };
        let a = item("acme/web", 1, "2026-10-19T12:00:00Z", PullState::Open);
        let b = item("acme/web", 2, "2026-10-19T12:00:00Z", PullState::Open);
        let accounts = dedupe_watched(vec![
            account("github", vec![], vec![a.clone(), b.clone()]),
            account("github.werk", vec![a.clone()], vec![b.clone()]),
        ]);
        // #1 is the second account's own; #2 shows under the first account that lists it.
        assert_eq!(accounts[0].watched, vec![b]);
        assert!(accounts[1].watched.is_empty());
    }

    #[test]
    fn saved_lists_without_states_still_load() {
        let old = r#"{"repo":"a/b","number":1,"title":"T","url":null,"draft":false,"updated":null,"author":"ada","ci":"passing"}"#;
        assert_eq!(serde_json::from_str::<PullRequestItem>(old).unwrap().state, PullState::Open);
        let account = r#"{"id":"github","name":"GitHub","login":"ada","mine":[],"reviews":[],"error":null,"errorKind":null}"#;
        assert!(serde_json::from_str::<AccountPullRequests>(account).unwrap().watched.is_empty());
    }

    fn pull(extra: Value) -> Value {
        let mut base = json!({"number": 7, "title": "Fix", "body": "<b>Hi</b>", "html_url": "https://github.com/a/b/pull/7",
            "user": {"login": "ada"}, "state": "open", "draft": false, "base": {"ref": "main", "repo": {"full_name": "a/b"}},
            "head": {"ref": "fix", "sha": "abc123"}, "additions": 3, "deletions": 1, "changed_files": 2,
            "mergeable": true, "mergeable_state": "clean", "created_at": "2026-10-18T12:00:00Z"});
        for (k, v) in extra.as_object().unwrap() {
            base[k] = v.clone();
        }
        base
    }

    #[test]
    fn rulesets_narrow_the_merge_methods() {
        let all: Vec<String> = MERGE_METHODS.iter().map(|m| m.to_string()).collect();
        let rules = json!([
            {"type": "deletion"},
            {"type": "pull_request", "parameters": {"allowed_merge_methods": ["squash"]}}
        ]);
        assert_eq!(rule_methods(all.clone(), &rules), vec!["squash"]);
        assert_eq!(rule_methods(all.clone(), &json!([{"type": "pull_request", "parameters": {}}])), all);
        assert_eq!(rule_methods(all.clone(), &Value::Null), all);
        assert_eq!(rules_path("feature/a b"), "/rules/branches/feature/a%20b");
    }

    #[test]
    fn detail_states_and_merge_notes() {
        let detail = parse_detail(&pull(json!({})), None).unwrap();
        assert_eq!(detail.id(), "a/b#7");
        assert_eq!(detail.body, "**Hi**");
        assert_eq!(detail.state, DetailState::Open);
        assert!(detail.can_merge && detail.is_open);
        assert_eq!(detail.merge_note, None);
        assert_eq!(detail.methods, vec!["merge", "squash", "rebase"]);

        let merged = parse_detail(&pull(json!({"state": "closed", "merged_at": "2026-10-19T12:00:00Z"})), None).unwrap();
        assert_eq!((merged.state, merged.can_merge, merged.merge_note.as_deref()), (DetailState::Merged, false, Some("merged")));
        let draft = parse_detail(&pull(json!({"draft": true})), None).unwrap();
        assert_eq!((draft.state, draft.can_merge, draft.is_open), (DetailState::Draft, false, true));
        let conflict = parse_detail(&pull(json!({"mergeable": false, "mergeable_state": "dirty"})), None).unwrap();
        assert_eq!((conflict.can_merge, conflict.merge_note.as_deref()), (false, Some("conflict")));
        let checking = parse_detail(&pull(json!({"mergeable": null, "mergeable_state": "unknown"})), None).unwrap();
        assert_eq!((checking.can_merge, checking.merge_note.as_deref()), (true, Some("checking")));
        let blocked = parse_detail(&pull(json!({"mergeable_state": "BLOCKED"})), None).unwrap();
        assert_eq!(blocked.merge_note.as_deref(), Some("blocked"));

        let repository =
            json!({"full_name": "a/b", "allow_merge_commit": false, "allow_rebase_merge": true, "permissions": {"push": false}});
        let read_only = parse_detail(&pull(json!({})), Some(&repository)).unwrap();
        assert_eq!(read_only.methods, vec!["squash", "rebase"]);
        assert_eq!((read_only.can_merge, read_only.merge_note.as_deref()), (false, Some("noAccess")));

        let mut blocked = parse_detail(&pull(json!({"mergeable_state": "blocked"})), None).unwrap();
        blocked.apply_viewer(
            &json!({"viewerPermission": "WRITE", "pullRequest": {"mergeStateStatus": "BLOCKED", "viewerCanMergeAsAdmin": false}}),
        );
        let blocked = blocked.finish();
        assert_eq!((blocked.can_merge, blocked.merge_note.as_deref()), (false, Some("blocked")));
        let mut admin = parse_detail(&pull(json!({"mergeable_state": "blocked"})), None).unwrap();
        admin.apply_viewer(
            &json!({"viewerPermission": "ADMIN", "pullRequest": {"mergeStateStatus": "BLOCKED", "viewerCanMergeAsAdmin": true}}),
        );
        assert!(admin.finish().can_merge);
        let mut triage = parse_detail(&pull(json!({})), None).unwrap();
        triage.apply_viewer(&json!({"viewerPermission": "TRIAGE", "pullRequest": {"mergeStateStatus": "CLEAN"}}));
        let triage = triage.finish();
        assert_eq!((triage.can_merge, triage.merge_note.as_deref()), (false, Some("noAccess")));

        let mut failing = parse_detail(&pull(json!({})), None).unwrap();
        failing.checks = parse_checks(&[json!({"name": "ci", "status": "completed", "conclusion": "failure"})], &[]);
        let failing = failing.finish();
        assert_eq!((failing.check_summary, failing.merge_note.as_deref(), failing.can_merge), (Ci::Failing, Some("unstable"), true));
    }

    #[test]
    fn job_id_only_for_github_actions() {
        assert_eq!(job_id("https://github.com/o/r/actions/runs/123/job/456"), Some(456));
        assert_eq!(job_id("https://github.com/o/r/actions/runs/123/job/456?pr=7"), Some(456));
        // A check run page, not a job; and another host.
        assert_eq!(job_id("https://github.com/o/r/runs/456"), None);
        assert_eq!(job_id("https://ci.example.com/actions/runs/1/job/2"), None);
    }

    #[test]
    fn job_steps() {
        let job = json!({"steps": [
            {"number": 1, "name": "Set up job", "status": "completed", "conclusion": "success"},
            {"number": 2, "name": "Test", "status": "completed", "conclusion": "failure"},
            {"number": 3, "name": "Upload", "status": "completed", "conclusion": "skipped"},
            {"number": 4, "name": "Post", "status": "in_progress"},
        ]});
        let steps = parse_steps(&job);
        let outcomes: Vec<CheckOutcome> = steps.iter().map(|s| s.outcome).collect();
        assert_eq!(outcomes, vec![CheckOutcome::Passing, CheckOutcome::Failing, CheckOutcome::Skipped, CheckOutcome::Pending]);
        assert_eq!(steps[3].name, "Post");
        assert!(steps[3].running && !steps[0].running);
        assert!(parse_steps(&json!({})).is_empty());
    }

    #[test]
    fn clean_log_drops_timestamps_and_colours() {
        let raw = "\u{FEFF}2026-10-20T12:00:01.1234567Z ##[group]Run cargo test\r\n2026-10-20T12:00:02.0000000Z \u{1B}[31merror:\u{1B}[0m it broke\nno stamp here\n";
        assert_eq!(clean_log(raw, LOG_LINES), ("##[group]Run cargo test\nerror: it broke\nno stamp here".to_string(), 0));
    }

    #[test]
    fn clean_log_keeps_the_end() {
        let raw: Vec<String> = (1..=10).map(|i| format!("line {i}")).collect();
        assert_eq!(clean_log(&raw.join("\n"), 3), ("line 8\nline 9\nline 10".to_string(), 7));
    }

    #[test]
    fn checks_failing_first() {
        let runs = [
            json!({"name": "lint", "status": "completed", "conclusion": "success", "html_url": "https://x.y/1"}),
            json!({"name": "build", "status": "in_progress"}),
            json!({"name": "docs", "status": "completed", "conclusion": "skipped"}),
            json!({"name": "test", "status": "completed", "conclusion": "timed_out", "details_url": "https://x.y/2"}),
        ];
        let statuses = [json!({"context": "deploy", "state": "error", "description": "", "target_url": "javascript:x"})];
        let checks = parse_checks(&runs, &statuses);
        let names: Vec<(&str, CheckOutcome, &str)> = checks.iter().map(|c| (c.name.as_str(), c.outcome, c.detail.as_str())).collect();
        assert_eq!(
            names,
            vec![
                ("test", CheckOutcome::Failing, "timed_out"),
                ("deploy", CheckOutcome::Failing, "error"),
                ("build", CheckOutcome::Pending, "in_progress"),
                ("lint", CheckOutcome::Passing, "success"),
                ("docs", CheckOutcome::Skipped, "skipped"),
            ]
        );
        assert_eq!(checks[0].url.as_deref(), Some("https://x.y/2"));
        // Only https links are kept, so the view never opens anything else.
        assert_eq!(checks[1].url, None);
    }

    #[test]
    fn one_timeline_oldest_first() {
        let commits = parse_commits(&[
            json!({"sha": "c1abcdef0", "commit": {"message": "Add parser\n\nBody", "author": {"name": "Ada L", "date": "2026-10-18T13:00:00Z"}}, "author": null}),
        ]);
        assert_eq!((commits[0].author.as_str(), commits[0].subject()), ("Ada L", "Add parser".to_string()));
        let events = parse_events(
            &[
                json!({"id": 1, "state": "APPROVED", "body": "", "user": {"login": "bob"}, "submitted_at": "2026-10-18T15:00:00Z"}),
                json!({"id": 2, "state": "COMMENTED", "body": "", "user": {"login": "bob"}, "submitted_at": "2026-10-18T15:01:00Z"}),
                json!({"id": 3, "state": "PENDING", "body": "draft", "user": {"login": "bob"}}),
            ],
            &[json!({"id": 4, "body": "<!-- bot -->Nice &amp; tidy", "user": {"login": "cy"}, "created_at": "2026-10-18T14:00:00Z"})],
            &[
                json!({"id": 5, "body": "typo", "path": "a.rs", "original_line": 3, "user": {"login": "cy"}, "created_at": "2026-10-18T14:30:00Z"}),
            ],
            &[
                json!({"id": 6, "event": "labeled", "label": {"name": "bug"}, "actor": {"login": "ada"}, "created_at": "2026-10-18T12:30:00Z"}),
                json!({"id": 7, "event": "subscribed", "actor": {"login": "ada"}, "created_at": "2026-10-18T12:31:00Z"}),
                json!({"id": 8, "event": "cross-referenced", "source": {"issue": {"number": 9, "title": "Crash", "repository": {"full_name": "a/c"}}}, "actor": {"login": "dee"}, "created_at": "2026-10-18T16:00:00Z"}),
            ],
            &commits,
        );
        let kinds: Vec<&EventKind> = events.iter().map(|e| &e.kind).collect();
        assert_eq!(
            kinds,
            vec![
                &EventKind::Activity { event: "labeled".into(), detail: "bug".into() },
                &EventKind::Commit { sha: "c1abcdef0".into() },
                &EventKind::Comment,
                &EventKind::LineComment { path: "a.rs".into(), line: Some(3) },
                &EventKind::Review { state: "APPROVED".into() },
                &EventKind::Activity { event: "cross-referenced".into(), detail: "a/c#9 Crash".into() },
            ]
        );
        assert_eq!(events[2].body, "Nice & tidy");
        assert_eq!(events[2].id, "comment-4");
        let json = serde_json::to_value(&events[3]).unwrap();
        assert_eq!((json["kind"].as_str(), json["path"].as_str(), json["line"].as_i64()), (Some("lineComment"), Some("a.rs"), Some(3)));
    }

    #[test]
    fn files_and_merging() {
        let files = parse_files(&[
            json!({"filename": "b.rs", "previous_filename": "a.rs", "status": "renamed", "additions": 1, "deletions": 0}),
            json!({"status": "added"}),
        ]);
        assert_eq!(files.len(), 1);
        assert_eq!((files[0].previous_path.as_deref(), files[0].patch.as_deref()), (Some("a.rs"), None));
        assert_eq!(merge_body("squash", Some("abc")), json!({"merge_method": "squash", "sha": "abc"}));
        assert_eq!(merge_body("merge", Some("")), json!({"merge_method": "merge"}));
        assert_eq!(merge_error(401, &json!({})).kind, ErrorKind::Auth);
        assert!(merge_error(409, &json!({"message": "Head branch was modified"})).message.starts_with("De branch is veranderd"));
        assert_eq!(
            merge_error(405, &json!({"message": "Pull Request is not mergeable"})).message,
            "GitHub kan deze pull request niet mergen (405). Pull Request is not mergeable"
        );
        assert_eq!(merge_error(500, &json!({})).message, "GitHub gaf een fout (500).");
    }

    #[test]
    fn open_first_sorts_newest_and_dedupes() {
        let items = vec![
            item("a/b", 1, "2026-10-17T12:00:00Z", PullState::Closed),
            item("a/b", 2, "2026-10-17T12:00:00Z", PullState::Open),
            item("a/b", 3, "2026-10-19T12:00:00Z", PullState::Open),
            item("a/b", 3, "2026-10-19T12:00:00Z", PullState::Open),
        ];
        assert_eq!(open_first(items).iter().map(|i| i.number).collect::<Vec<_>>(), vec![3, 2, 1]);
    }

    #[test]
    fn graphql_snapshot_parses_checks_reviews_comments_and_conflicts() {
        let root = json!({
            "data": {
                "repository": {
                    "pullRequest": {
                        "title": "Fix it",
                        "url": "https://github.com/a/b/pull/1",
                        "state": "OPEN",
                        "merged": false,
                        "isDraft": false,
                        "mergeable": "CONFLICTING",
                        "mergeStateStatus": "DIRTY",
                        "baseRefName": "main",
                        "headRefName": "fix/it",
                        "headRefOid": "abc123",
                        "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
                            {"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "FAILURE"},
                            {"__typename": "CheckRun", "name": "lint", "status": "IN_PROGRESS", "conclusion": null},
                            {"__typename": "StatusContext", "context": "ci/legacy", "state": "SUCCESS"}
                        ]}}}}]},
                        "reviews": {"nodes": [
                            {"databaseId": 10, "state": "PENDING", "body": "draft", "author": {"__typename": "User", "login": "ann"}},
                            {"databaseId": 11, "state": "CHANGES_REQUESTED", "body": "Please fix", "author": {"__typename": "Bot", "login": "coderabbitai"}}
                        ]},
                        "comments": {"nodes": [
                            {"databaseId": 20, "body": "Later", "createdAt": "2026-11-19T10:05:00Z", "author": {"__typename": "Bot", "login": "coderabbitai"}}
                        ]},
                        "reviewThreads": {"nodes": [{"path": "a.rs", "comments": {"nodes": [
                            {"databaseId": 21, "body": "Here", "createdAt": "2026-11-19T10:00:00Z", "author": {"__typename": "User", "login": "bob"}}
                        ]}}]}
                    }
                }
            }
        });
        let snap = parse_graphql_snapshot(&root, "a/b", 1, "https://github.com/a/b/pull/1").unwrap();
        assert_eq!(snap.state, "open");
        assert!(snap.conflicted);
        assert_eq!(snap.merge_state, "dirty");
        assert_eq!(snap.base_branch, "main");
        assert_eq!(snap.head_branch, "fix/it");
        assert_eq!(snap.failing_checks(), vec!["build"]);
        assert_eq!(snap.reviews.len(), 1);
        assert_eq!(snap.reviews[0].author, "coderabbitai[bot]");
        assert_eq!(snap.comment_ids, vec!["line-21", "comment-20"]);
        assert!(snapshot_query_body("no-owner", 1).is_none());
        assert!(parse_graphql_snapshot(&json!({"data": {"repository": null}}), "a/b", 1, "").is_none());
    }

    #[test]
    fn graphql_snapshot_counts_only_newest_check_run() {
        let make = |newest: &str| {
            json!({
                "data": {
                    "repository": {
                        "pullRequest": {
                            "title": "Fix it",
                            "state": "OPEN",
                            "merged": false,
                            "isDraft": false,
                            "mergeable": "MERGEABLE",
                            "mergeStateStatus": "BLOCKED",
                            "baseRefName": "main",
                            "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
                                {"__typename": "CheckRun", "name": "template", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-21T17:50:18Z", "databaseId": 1},
                                {"__typename": "CheckRun", "name": "template", "status": "COMPLETED", "conclusion": newest, "startedAt": "2026-11-21T17:53:48Z", "databaseId": 3},
                                {"__typename": "CheckRun", "name": "template", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-21T17:52:21Z", "databaseId": 2},
                                {"__typename": "CheckRun", "name": "build", "status": "IN_PROGRESS", "conclusion": null, "startedAt": "2026-11-21T17:50:43Z", "databaseId": 4}
                            ]}}}}]},
                            "reviews": {"nodes": []},
                            "comments": {"nodes": []},
                            "reviewThreads": {"nodes": []}
                        }
                    }
                }
            })
        };
        let passing = parse_graphql_snapshot(&make("SUCCESS"), "a/b", 1, "").unwrap();
        assert!(passing.failing_checks().is_empty());

        let failing = parse_graphql_snapshot(&make("FAILURE"), "a/b", 1, "").unwrap();
        assert_eq!(failing.failing_checks(), vec!["template"]);

        assert!(snapshot_batch_body(&[("a/b", 1), ("c/d", 2)]).is_some());
    }

    #[test]
    fn organization_discovery_and_watch_merging() {
        let bodies = organization_bodies();
        assert!(bodies[0]["query"].as_str().unwrap().contains("organizations(first: 100)"));
        assert!(bodies[1]["query"].as_str().unwrap().contains("ORGANIZATION_MEMBER"));

        let memberships = json!({
            "data": { "viewer": { "login": "ada", "organizations": { "nodes": [
                { "login": "acme" }, { "login": "Globex" }, { "login": "ACME" }, { "login": "ada" }
            ] } } }
        });
        assert_eq!(parse_organizations(&memberships), vec!["acme", "Globex"]);

        let owners = json!({
            "data": { "viewer": { "login": "ada", "repositories": { "nodes": [
                { "owner": { "login": "ada" } },
                { "owner": { "login": "acme" } },
                { "owner": { "login": "initech" } },
                { "owner": { "login": "acme" } }
            ] } } }
        });
        assert_eq!(parse_organizations(&owners), vec!["acme", "initech"]);

        let refused = json!({ "errors": [{ "message": "Resource not accessible" }] });
        assert!(parse_organizations(&refused).is_empty());

        let merged = including_organizations(&["acme".into(), "Globex".into(), "bad/org".into()], &["ACME".into()], Some("ada"));
        assert_eq!(merged, vec!["ACME", "Globex", "user:ada"]);
        assert_eq!(watch_search("user:ada", false), "is:pr is:open archived:false user:ada sort:updated-desc");
        assert_eq!(watch_search("Globex", true), "is:pr is:closed archived:false org:Globex sort:updated-desc");
    }
}
