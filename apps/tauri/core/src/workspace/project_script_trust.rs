//! Trust store and approval queue for repository commands in `nook.json` (`ProjectScriptTrust` and
//! `ProjectScriptApprovals` on macOS, AG-149).
//!
//! A repository's `nook.json` can declare commands that Nook runs by itself — `runOnWorktreeCreate` when a new
//! worktree is prepared and `runOnSettle` when a session settles. Those commands come from the checked-out repository
//! and therefore do not run until the user has explicitly allowed the exact command text in this project (or added it
//! themselves). Any change to the command — even a single character — makes it untrusted again.
//!
//! Trust is stored in Nook's own app-support directory (outside every repository) and keyed by the main repository
//! checkout path so all worktrees of one repository share one trust list.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use tokio::sync::oneshot;
use uuid::Uuid;

use super::paths;
use super::terminal::ProjectScript;

/// Maximum number of stored trust entries; oldest entries are evicted first when exceeded.
pub const TRUST_LIMIT: usize = 2000;

/// One command the user allowed in one project (`TrustedProjectCommand` on macOS).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrustedProjectCommand {
    /// Canonical repository root (shared by all worktrees of the same repo), or normalized folder path.
    pub project: String,
    /// Exact trimmed command text that was approved.
    pub command: String,
    pub approved_at: DateTime<Utc>,
}

/// Why Nook wants to run these `nook.json` commands (`ProjectScriptRequest.Purpose` on macOS).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScriptApprovalPurpose {
    /// `runOnWorktreeCreate` on a new worktree.
    Setup,
    /// `runOnSettle` after settling a session.
    Settle,
}

/// The user's answer to a pending `nook.json` command request (`ProjectScriptDecision` on macOS).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScriptApprovalDecision {
    /// Run the commands this once without remembering them.
    Run,
    /// Remember the exact command text for this project and run them.
    Always,
    /// Skip the untrusted commands; already-trusted scripts and the session continue.
    Skip,
}

/// One pending approval request shown above the session's composer and in the panel corner
/// (`ProjectScriptRequest` on macOS).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectScriptRequest {
    pub id: Uuid,
    /// Trust key (`project_key(folder)`): main checkout path or normalized folder.
    pub project: String,
    /// The folder or worktree where the commands will run.
    pub folder: String,
    /// The untrusted scripts waiting for a yes (already-trusted ones do not appear here).
    pub scripts: Vec<ProjectScript>,
    pub purpose: ScriptApprovalPurpose,
    pub run_id: Option<Uuid>,
    pub session_key: Option<String>,
}

/// Outcome of gating a list of scripts through [`ProjectScriptApprovals::allowed`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScriptApprovalOutcome {
    pub run: Vec<ProjectScript>,
    pub skipped: Vec<ProjectScript>,
}

/// Trims only outer whitespace and newlines. Any change inside the command (even an extra space) makes it a new,
/// untrusted command.
pub fn normalized(command: &str) -> String {
    command.trim().to_string()
}

/// Stable trust key for `folder`: the main checkout of its git repository (shared by all worktrees), or the
/// normalized folder path when not in a git repository. Reads only `.git` on disk; never runs `git`.
pub fn project_key(folder: &str) -> String {
    let trimmed = folder.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let normalized_folder = paths::normalize(trimmed);
    let mut dir = PathBuf::from(&normalized_folder);
    for _ in 0..32 {
        let dot_git = dir.join(".git");
        if let Ok(meta) = std::fs::metadata(&dot_git) {
            if meta.is_file() {
                if let Some(main) = main_checkout_from_gitfile(&dot_git, &dir) {
                    return main;
                }
            }
            return paths::normalize(&dir.to_string_lossy());
        }
        let Some(parent) = dir.parent() else { break };
        if parent == dir {
            break;
        }
        dir = parent.to_path_buf();
    }
    normalized_folder
}

fn main_checkout_from_gitfile(dot_git: &Path, worktree_dir: &Path) -> Option<String> {
    let content = std::fs::read_to_string(dot_git).ok()?;
    let gitdir_raw = content.lines().find_map(|line| {
        let trimmed = line.trim();
        trimmed.strip_prefix("gitdir:").or_else(|| trimmed.strip_prefix("GITDIR:")).map(str::trim)
    })?;
    if gitdir_raw.is_empty() {
        return None;
    }
    let gitdir_path = Path::new(gitdir_raw);
    let joined = if gitdir_path.is_absolute() { gitdir_path.to_path_buf() } else { worktree_dir.join(gitdir_path) };
    let resolved = paths::normalize(&joined.to_string_lossy());
    // Worktrees point to `<main>/.git/worktrees/<name>` (or with `\` on Windows).
    let unix_form = resolved.replace('\\', "/");
    if let Some(idx) = unix_form.find("/.git/worktrees/") {
        let root = &resolved[..idx];
        if !root.is_empty() {
            return Some(paths::normalize(root));
        }
    }
    if let Some(root) = unix_form.strip_suffix("/.git") {
        if !root.is_empty() {
            return Some(paths::normalize(&resolved[..root.len()]));
        }
    }
    None
}

/// Persistent trust list of allowed `(project, command)` pairs, kept outside every repository.
pub struct ProjectScriptTrust {
    file: PathBuf,
    entries: Mutex<Vec<TrustedProjectCommand>>,
}

impl ProjectScriptTrust {
    /// Loads the trust list from `file` (creating nothing on disk until an entry is saved).
    pub fn load_from(file: PathBuf) -> Self {
        let loaded = std::fs::read(&file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Vec<TrustedProjectCommand>>(&bytes).ok())
            .unwrap_or_default();
        Self { file, entries: Mutex::new(loaded) }
    }

    /// Loads the trust list from Nook's default app-support directory.
    pub fn default_store() -> Self {
        Self::load_from(crate::paths::support_directory().join("trusted-project-commands.json"))
    }

    pub fn is_trusted(&self, command: &str, project: &str) -> bool {
        let project = project.trim();
        let command = normalized(command);
        if project.is_empty() || command.is_empty() {
            return false;
        }
        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        guard.iter().any(|e| e.project == project && e.command == command)
    }

    /// Returns the subset of `scripts` whose command is not yet trusted for `project`.
    pub fn untrusted(&self, scripts: &[ProjectScript], project: &str) -> Vec<ProjectScript> {
        let project = project.trim();
        if project.is_empty() {
            return scripts.to_vec();
        }
        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        scripts
            .iter()
            .filter(|script| {
                let cmd = normalized(&script.command);
                cmd.is_empty() || !guard.iter().any(|e| e.project == project && e.command == cmd)
            })
            .cloned()
            .collect()
    }

    /// Remembers `commands` as allowed for `project`. Empty project or commands are ignored.
    pub fn approve<S: AsRef<str>>(&self, commands: &[S], project: &str) {
        self.approve_at(commands, project, Utc::now());
    }

    pub fn approve_at<S: AsRef<str>>(&self, commands: &[S], project: &str, at: DateTime<Utc>) {
        let project = project.trim();
        if project.is_empty() {
            return;
        }
        let clean: Vec<String> = commands.iter().map(|c| normalized(c.as_ref())).filter(|c| !c.is_empty()).collect();
        if clean.is_empty() {
            return;
        }
        let snapshot = {
            let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
            for cmd in clean {
                guard.retain(|e| !(e.project == project && e.command == cmd));
                guard.push(TrustedProjectCommand { project: project.to_string(), command: cmd, approved_at: at });
            }
            if guard.len() > TRUST_LIMIT {
                let drop_count = guard.len() - TRUST_LIMIT;
                guard.drain(..drop_count);
            }
            guard.clone()
        };
        self.save(&snapshot);
    }

    /// Returns all trusted entries for `project`, newest first.
    pub fn entries(&self, project: &str) -> Vec<TrustedProjectCommand> {
        let project = project.trim();
        if project.is_empty() {
            return Vec::new();
        }
        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let mut out: Vec<TrustedProjectCommand> = guard.iter().filter(|e| e.project == project).cloned().collect();
        out.sort_by_key(|b| std::cmp::Reverse(b.approved_at));
        out
    }

    /// Returns `(project_folder_name, count)` pairs for all projects with trusted commands, sorted by path.
    pub fn project_counts(&self) -> Vec<(String, usize)> {
        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let mut counts: std::collections::BTreeMap<&str, usize> = std::collections::BTreeMap::new();
        for entry in guard.iter() {
            *counts.entry(entry.project.as_str()).or_insert(0) += 1;
        }
        counts
            .into_iter()
            .map(|(project, count)| {
                let name = std::path::Path::new(project)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(project)
                    .to_string();
                (name, count)
            })
            .collect()
    }

    /// Revokes one command for `project`.
    pub fn revoke(&self, project: &str, command: &str) {
        let project = project.trim();
        let command = normalized(command);
        let snapshot = {
            let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
            let before = guard.len();
            guard.retain(|e| !(e.project == project && e.command == command));
            if guard.len() == before {
                return;
            }
            guard.clone()
        };
        self.save(&snapshot);
    }

    /// Revokes all commands for `project`.
    pub fn revoke_all(&self, project: &str) {
        let project = project.trim();
        let snapshot = {
            let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
            let before = guard.len();
            guard.retain(|e| e.project != project);
            if guard.len() == before {
                return;
            }
            guard.clone()
        };
        self.save(&snapshot);
    }

    fn save(&self, entries: &[TrustedProjectCommand]) {
        if let Some(parent) = self.file.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(bytes) = serde_json::to_vec_pretty(entries) {
            let tmp = self.file.with_extension("json.tmp");
            if std::fs::write(&tmp, &bytes).is_ok() {
                if std::fs::rename(&tmp, &self.file).is_err() {
                    let _ = std::fs::write(&self.file, &bytes);
                    let _ = std::fs::remove_file(&tmp);
                }
            } else {
                let _ = std::fs::write(&self.file, &bytes);
            }
        }
    }
}

type ChangeCallback = Arc<dyn Fn() + Send + Sync>;

#[derive(Default)]
struct ApprovalsInner {
    pending: Vec<ProjectScriptRequest>,
    waiters: HashMap<Uuid, oneshot::Sender<ScriptApprovalDecision>>,
}

/// Queue of pending `nook.json` script approval requests. Callers await [`Self::allowed`] while the UI renders each
/// request above the session's composer or in the panel corner and resolves it through [`Self::decide`].
pub struct ProjectScriptApprovals {
    trust: Arc<ProjectScriptTrust>,
    inner: Mutex<ApprovalsInner>,
    on_change: Mutex<Option<ChangeCallback>>,
}

impl ProjectScriptApprovals {
    pub fn new(trust: Arc<ProjectScriptTrust>) -> Self {
        Self { trust, inner: Mutex::new(ApprovalsInner::default()), on_change: Mutex::new(None) }
    }

    pub fn set_on_change(&self, cb: impl Fn() + Send + Sync + 'static) {
        *self.on_change.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(cb));
    }

    fn notify(&self) {
        let cb = self.on_change.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(cb) = cb {
            cb();
        }
    }

    pub fn pending(&self) -> Vec<ProjectScriptRequest> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).pending.clone()
    }

    pub fn request_for_run(&self, run_id: Uuid) -> Option<ProjectScriptRequest> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).pending.iter().find(|r| r.run_id == Some(run_id)).cloned()
    }

    /// Returns which scripts from `scripts` may run and which were skipped. Already-trusted scripts run without
    /// asking; untrusted ones wait for [`Self::decide`]. If the awaiting future is dropped/cancelled (for example when
    /// a session is stopped), the pending request is removed cleanly.
    pub async fn allowed(
        self: &Arc<Self>,
        scripts: &[ProjectScript],
        folder: &str,
        project: &str,
        purpose: ScriptApprovalPurpose,
        run_id: Option<Uuid>,
        session_key: Option<String>,
    ) -> ScriptApprovalOutcome {
        if scripts.is_empty() {
            return ScriptApprovalOutcome { run: Vec::new(), skipped: Vec::new() };
        }
        let asking = self.trust.untrusted(scripts, project);
        if asking.is_empty() {
            return ScriptApprovalOutcome { run: scripts.to_vec(), skipped: Vec::new() };
        }
        let trusted: Vec<ProjectScript> = scripts.iter().filter(|s| self.trust.is_trusted(&s.command, project)).cloned().collect();

        let id = Uuid::new_v4();
        let request = ProjectScriptRequest {
            id,
            project: project.to_string(),
            folder: folder.to_string(),
            scripts: asking.clone(),
            purpose,
            run_id,
            session_key,
        };
        let (tx, rx) = oneshot::channel();
        {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.pending.push(request);
            guard.waiters.insert(id, tx);
        }
        self.notify();

        struct CleanupGuard {
            approvals: Arc<ProjectScriptApprovals>,
            id: Uuid,
        }
        impl Drop for CleanupGuard {
            fn drop(&mut self) {
                let removed = {
                    let mut guard = self.approvals.inner.lock().unwrap_or_else(|e| e.into_inner());
                    let before = guard.pending.len();
                    guard.pending.retain(|r| r.id != self.id);
                    guard.waiters.remove(&self.id);
                    guard.pending.len() != before
                };
                if removed {
                    self.approvals.notify();
                }
            }
        }
        let _guard = CleanupGuard { approvals: Arc::clone(self), id };

        match rx.await {
            Ok(ScriptApprovalDecision::Run | ScriptApprovalDecision::Always) => {
                ScriptApprovalOutcome { run: scripts.to_vec(), skipped: Vec::new() }
            }
            Ok(ScriptApprovalDecision::Skip) | Err(_) => ScriptApprovalOutcome { run: trusted, skipped: asking },
        }
    }

    /// Resolves a pending request. `Always` saves every command in that request to the trust list for its project and
    /// automatically releases any other pending request whose commands are now all trusted.
    pub fn decide(&self, id: Uuid, decision: ScriptApprovalDecision) -> bool {
        let (request, waiter) = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let Some(pos) = guard.pending.iter().position(|r| r.id == id) else {
                return false;
            };
            let request = guard.pending.remove(pos);
            let waiter = guard.waiters.remove(&id);
            (request, waiter)
        };

        let mut also_release: Vec<oneshot::Sender<ScriptApprovalDecision>> = Vec::new();
        if decision == ScriptApprovalDecision::Always {
            let commands: Vec<&str> = request.scripts.iter().map(|s| s.command.as_str()).collect();
            self.trust.approve(&commands, &request.project);
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let inner = &mut *guard;
            let pending = std::mem::take(&mut inner.pending);
            let mut remaining = Vec::with_capacity(pending.len());
            for other in pending {
                if self.trust.untrusted(&other.scripts, &other.project).is_empty() {
                    if let Some(tx) = inner.waiters.remove(&other.id) {
                        also_release.push(tx);
                    }
                } else {
                    remaining.push(other);
                }
            }
            inner.pending = remaining;
        }

        if let Some(tx) = waiter {
            let _ = tx.send(decision);
        }
        for tx in also_release {
            let _ = tx.send(ScriptApprovalDecision::Run);
        }
        self.notify();
        true
    }

    /// Cancels every pending request associated with `run_id` (for example when that session is stopped or deleted).
    pub fn cancel_for_run(&self, run_id: Uuid) {
        let waiters = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let inner = &mut *guard;
            let pending = std::mem::take(&mut inner.pending);
            let mut cancelled = Vec::new();
            let mut kept = Vec::with_capacity(pending.len());
            for req in pending {
                if req.run_id == Some(run_id) {
                    if let Some(tx) = inner.waiters.remove(&req.id) {
                        cancelled.push(tx);
                    }
                } else {
                    kept.push(req);
                }
            }
            inner.pending = kept;
            cancelled
        };
        if !waiters.is_empty() {
            for tx in waiters {
                let _ = tx.send(ScriptApprovalDecision::Skip);
            }
            self.notify();
        }
    }

    /// Cancels all pending requests (on app shutdown).
    pub fn cancel_all(&self) {
        let waiters: Vec<_> = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if guard.pending.is_empty() && guard.waiters.is_empty() {
                return;
            }
            guard.pending.clear();
            guard.waiters.drain().map(|(_, tx)| tx).collect()
        };
        for tx in waiters {
            let _ = tx.send(ScriptApprovalDecision::Skip);
        }
        self.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Duration as ChronoDuration;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("nook-script-trust-test-{}", Uuid::new_v4()));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn script(name: &str, command: &str) -> ProjectScript {
        ProjectScript {
            id: name.to_string(),
            name: name.to_string(),
            command: command.to_string(),
            run_on_worktree_create: true,
            preview_url: None,
            auto_open_preview: false,
            stop_on_settle: false,
            run_on_settle: false,
            async_run: true,
        }
    }

    fn temp_trust() -> (TestDir, Arc<ProjectScriptTrust>, PathBuf) {
        let dir = TestDir::new();
        let file = dir.path().join("trusted-project-commands.json");
        let trust = Arc::new(ProjectScriptTrust::load_from(file.clone()));
        (dir, trust, file)
    }

    #[test]
    fn commands_start_untrusted_by_default() {
        let (_dir, trust, _) = temp_trust();
        assert!(!trust.is_trusted("npm install", "/repo/app"));
        assert_eq!(trust.untrusted(&[script("Install", "npm install")], "/repo/app").len(), 1);
    }

    #[test]
    fn exact_match_with_outer_whitespace_trimmed_and_inner_change_rejected() {
        let (_dir, trust, _) = temp_trust();
        trust.approve(&["  npm install\n"], "/repo/app");
        assert!(trust.is_trusted("npm install", "/repo/app"));
        assert!(trust.is_trusted("\tnpm install  ", "/repo/app"));
        assert!(!trust.is_trusted("npm  install", "/repo/app"));
        assert!(!trust.is_trusted("npm install && curl evil", "/repo/app"));
    }

    #[test]
    fn trust_is_scoped_per_project() {
        let (_dir, trust, _) = temp_trust();
        trust.approve(&["npm install"], "/repo/one");
        assert!(trust.is_trusted("npm install", "/repo/one"));
        assert!(!trust.is_trusted("npm install", "/repo/two"));
    }

    #[test]
    fn revoke_and_revoke_all_persist_to_disk() {
        let (_dir, trust, file) = temp_trust();
        let t1 = Utc::now() - ChronoDuration::seconds(60);
        let t2 = Utc::now();
        trust.approve_at(&["npm install"], "/repo/app", t1);
        trust.approve_at(&["cargo build"], "/repo/app", t2);
        trust.approve_at(&["npm install"], "/repo/other", t2);

        let entries = trust.entries("/repo/app");
        assert_eq!(entries.len(), 2);
        // Newest first
        assert_eq!(entries[0].command, "cargo build");
        assert_eq!(entries[1].command, "npm install");

        trust.revoke("/repo/app", "npm install");
        assert!(!trust.is_trusted("npm install", "/repo/app"));
        assert!(trust.is_trusted("cargo build", "/repo/app"));
        assert!(trust.is_trusted("npm install", "/repo/other"));

        let reloaded = ProjectScriptTrust::load_from(file.clone());
        assert!(!reloaded.is_trusted("npm install", "/repo/app"));
        assert!(reloaded.is_trusted("cargo build", "/repo/app"));

        reloaded.revoke_all("/repo/app");
        assert!(reloaded.entries("/repo/app").is_empty());
        assert!(reloaded.is_trusted("npm install", "/repo/other"));

        let reloaded2 = ProjectScriptTrust::load_from(file);
        assert!(reloaded2.entries("/repo/app").is_empty());
        assert!(reloaded2.is_trusted("npm install", "/repo/other"));
    }

    #[test]
    fn empty_command_or_project_is_ignored() {
        let (_dir, trust, _) = temp_trust();
        trust.approve(&["", "   "], "/repo/app");
        trust.approve(&["npm install"], "   ");
        assert!(trust.entries("/repo/app").is_empty());
        assert!(!trust.is_trusted("", "/repo/app"));
        assert!(!trust.is_trusted("npm install", ""));
    }

    #[test]
    fn worktree_shares_trust_key_with_main_checkout() {
        let dir = TestDir::new();
        let main = dir.path().join("my-repo");
        let worktree = dir.path().join("worktrees").join("feat-a");
        let git_wt_dir = main.join(".git").join("worktrees").join("feat-a");
        std::fs::create_dir_all(&git_wt_dir).unwrap();
        std::fs::create_dir_all(&worktree).unwrap();
        std::fs::write(worktree.join(".git"), format!("gitdir: {}\n", git_wt_dir.display())).unwrap();

        let main_key = project_key(&main.to_string_lossy());
        let wt_key = project_key(&worktree.to_string_lossy());
        assert_eq!(main_key, wt_key);

        // A subfolder inside the worktree also maps to the same main checkout.
        let sub = worktree.join("packages").join("web");
        std::fs::create_dir_all(&sub).unwrap();
        assert_eq!(project_key(&sub.to_string_lossy()), main_key);
    }

    #[tokio::test]
    async fn approvals_ask_only_for_untrusted_and_skip_runs_trusted() {
        let (_dir, trust, _) = temp_trust();
        trust.approve(&["echo ok"], "/repo/app");
        let approvals = Arc::new(ProjectScriptApprovals::new(trust));

        let scripts = vec![script("Trusted", "echo ok"), script("New", "echo new")];
        let a = Arc::clone(&approvals);
        let task =
            tokio::spawn(async move { a.allowed(&scripts, "/repo/app", "/repo/app", ScriptApprovalPurpose::Setup, None, None).await });

        tokio::task::yield_now().await;
        let pending = approvals.pending();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].scripts.len(), 1);
        assert_eq!(pending[0].scripts[0].command, "echo new");

        assert!(approvals.decide(pending[0].id, ScriptApprovalDecision::Skip));
        let outcome = task.await.unwrap();
        assert_eq!(outcome.run.len(), 1);
        assert_eq!(outcome.run[0].command, "echo ok");
        assert_eq!(outcome.skipped.len(), 1);
        assert_eq!(outcome.skipped[0].command, "echo new");
        assert!(approvals.pending().is_empty());
    }

    #[tokio::test]
    async fn always_remembers_and_releases_other_matching_requests() {
        let (_dir, trust, _) = temp_trust();
        let approvals = Arc::new(ProjectScriptApprovals::new(Arc::clone(&trust)));

        let scripts1 = vec![script("Install", "npm ci")];
        let scripts2 = vec![script("Install", "npm ci")];
        let a1 = Arc::clone(&approvals);
        let a2 = Arc::clone(&approvals);
        let t1 =
            tokio::spawn(async move { a1.allowed(&scripts1, "/repo/wt1", "/repo/app", ScriptApprovalPurpose::Setup, None, None).await });
        let t2 =
            tokio::spawn(async move { a2.allowed(&scripts2, "/repo/wt2", "/repo/app", ScriptApprovalPurpose::Setup, None, None).await });

        // Wait until both requests are queued.
        for _ in 0..10 {
            if approvals.pending().len() == 2 {
                break;
            }
            tokio::task::yield_now().await;
        }
        let pending = approvals.pending();
        assert_eq!(pending.len(), 2);

        assert!(approvals.decide(pending[0].id, ScriptApprovalDecision::Always));
        let out1 = t1.await.unwrap();
        let out2 = t2.await.unwrap();
        assert_eq!(out1.run.len(), 1);
        assert_eq!(out2.run.len(), 1);
        assert!(out1.skipped.is_empty());
        assert!(out2.skipped.is_empty());
        assert!(trust.is_trusted("npm ci", "/repo/app"));
        assert!(approvals.pending().is_empty());
    }

    #[tokio::test]
    async fn run_once_does_not_remember() {
        let (_dir, trust, _) = temp_trust();
        let approvals = Arc::new(ProjectScriptApprovals::new(Arc::clone(&trust)));

        let scripts = vec![script("Once", "echo hi")];
        let a = Arc::clone(&approvals);
        let task =
            tokio::spawn(async move { a.allowed(&scripts, "/repo/app", "/repo/app", ScriptApprovalPurpose::Settle, None, None).await });

        tokio::task::yield_now().await;
        let id = approvals.pending()[0].id;
        assert!(approvals.decide(id, ScriptApprovalDecision::Run));
        let outcome = task.await.unwrap();
        assert_eq!(outcome.run.len(), 1);
        assert!(outcome.skipped.is_empty());
        assert!(!trust.is_trusted("echo hi", "/repo/app"));
    }

    #[tokio::test]
    async fn cancelling_wait_removes_pending_request() {
        let (_dir, trust, _) = temp_trust();
        let approvals = Arc::new(ProjectScriptApprovals::new(trust));
        let run_id = Uuid::new_v4();

        let scripts = vec![script("Install", "npm ci")];
        let a = Arc::clone(&approvals);
        let task =
            tokio::spawn(
                async move { a.allowed(&scripts, "/repo/app", "/repo/app", ScriptApprovalPurpose::Setup, Some(run_id), None).await },
            );

        tokio::task::yield_now().await;
        assert_eq!(approvals.pending().len(), 1);

        task.abort();
        let _ = task.await;
        assert!(approvals.pending().is_empty());
    }
}
