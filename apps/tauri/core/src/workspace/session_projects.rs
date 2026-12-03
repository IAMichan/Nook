//! Multi-project tracking for sessions (`SessionProjects`, #1549) and project creation / GitHub source parsing
//! (`AddProjectSource`, #1482) — part of AG-113.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

use super::git::Git;
use super::source_control_rules::CloneLayout;
use crate::i18n::{tr, trf};

/// Where a folder lies in git: the top of the working tree it is in (`checkout`, a main checkout or a linked
/// worktree) and the repository's main checkout (`root`, the project).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepoLocation {
    pub checkout: String,
    pub root: String,
}

static LOCATION_CACHE: LazyLock<Mutex<HashMap<String, Option<RepoLocation>>>> = LazyLock::new(Default::default);

/// Tracks additional git repositories a session edits besides its own (`SessionProjects` on macOS, #1549).
pub struct SessionProjects;

impl SessionProjects {
    /// At most this many other projects are remembered for one session.
    pub const LIMIT: usize = 6;

    /// Returns `projects` with the checkout of `file` appended when `file` lies inside another git repository
    /// than `own`; `None` when nothing changes (inside `own`, outside any git repo, same repo root, or already listed).
    pub fn adding(file: &str, own: &str, projects: &[String]) -> Option<Vec<String>> {
        if file.is_empty() || own.is_empty() || projects.len() >= Self::LIMIT {
            return None;
        }
        let abs = Self::absolute(file, own);
        if !Path::new(&abs).is_absolute() {
            return None;
        }
        // Inside the session's own folder: nothing to look up.
        let norm_file = super::paths::normalize(&abs);
        let norm_own = super::paths::normalize(own);
        let own_prefix = format!("{}/", norm_own.trim_end_matches('/'));
        if norm_file == norm_own || norm_file.starts_with(&own_prefix) {
            return None;
        }
        let parent = Path::new(&abs).parent()?;
        let found = Self::locate(parent)?;
        if Self::root_of(Path::new(own)).as_deref() == Some(found.root.as_str()) {
            return None;
        }
        let found_norm = super::paths::normalize(&found.checkout);
        if projects.iter().any(|p| super::paths::normalize(p) == found_norm) {
            return None;
        }
        let mut next = projects.to_vec();
        next.push(found.checkout);
        Some(next)
    }

    /// Resolves `path` against `cwd` when relative.
    pub fn absolute(path: &str, cwd: &str) -> String {
        let p = Path::new(path);
        if p.is_absolute() || cwd.is_empty() {
            return path.to_string();
        }
        Path::new(cwd).join(p).to_string_lossy().into_owned()
    }

    /// The main checkout of the repository `folder` lies in (walking `.git` without spawning git).
    pub fn root_of(folder: &Path) -> Option<String> {
        Self::locate(folder).map(|l| l.root)
    }

    /// Walks up to 24 ancestors looking for `.git` (directory or worktree pointer file), cached per folder.
    pub fn locate(folder: &Path) -> Option<RepoLocation> {
        let key = super::paths::normalize(&folder.to_string_lossy());
        if key.is_empty() {
            return None;
        }
        if let Ok(guard) = LOCATION_CACHE.lock() {
            if let Some(hit) = guard.get(&key) {
                return hit.clone();
            }
        }
        let found = Self::read(folder);
        if let Ok(mut guard) = LOCATION_CACHE.lock() {
            if guard.len() > 2_000 {
                guard.clear();
            }
            guard.insert(key, found.clone());
        }
        found
    }

    fn read(folder: &Path) -> Option<RepoLocation> {
        let home = dirs::home_dir();
        let mut current = std::fs::canonicalize(folder).unwrap_or_else(|_| folder.to_path_buf());
        for _ in 0..24 {
            current.parent()?;
            if home.as_deref() == Some(current.as_path()) {
                return None;
            }
            let dot_git = current.join(".git");
            if let Ok(meta) = std::fs::metadata(&dot_git) {
                let checkout = current.to_string_lossy().into_owned();
                if meta.is_dir() {
                    return Some(RepoLocation { checkout: checkout.clone(), root: checkout });
                }
                if meta.is_file() {
                    if let Ok(text) = std::fs::read_to_string(&dot_git) {
                        if let Some(target) = text.lines().find_map(|l| l.strip_prefix("gitdir:")).map(str::trim) {
                            let git_dir: PathBuf =
                                if Path::new(target).is_absolute() { PathBuf::from(target) } else { current.join(target) };
                            let normalized = git_dir.to_string_lossy().replace('\\', "/");
                            if let Some(idx) = normalized.find("/.git/worktrees/") {
                                // Canonicalized like `checkout` above, so roots compare equal on Windows (`\\?\` prefix,
                                // separators, short names).
                                let raw_root = &normalized[..idx];
                                let root = std::fs::canonicalize(raw_root)
                                    .map(|p| p.to_string_lossy().into_owned())
                                    .unwrap_or_else(|_| raw_root.to_string());
                                if !root.is_empty() {
                                    return Some(RepoLocation { checkout, root });
                                }
                            }
                        }
                    }
                    return Some(RepoLocation { checkout: checkout.clone(), root: checkout });
                }
            }
            let parent = current.parent()?;
            if parent == current {
                return None;
            }
            current = parent.to_path_buf();
        }
        None
    }

    /// Deduplicated display names of `projects`, excluding `own`.
    pub fn names(projects: &[String], own: &str) -> Vec<String> {
        let mut seen: HashSet<String> = HashSet::new();
        seen.insert(own.to_string());
        let mut out = Vec::new();
        for p in projects {
            let trimmed = p.trim_end_matches(['/', '\\']);
            let leaf = Path::new(trimmed).file_name().and_then(|n| n.to_str()).unwrap_or("").trim();
            if !leaf.is_empty() && seen.insert(leaf.to_string()) {
                out.push(leaf.to_string());
            }
        }
        out
    }

    /// Standardizes a project folder path so duplicates (trailing slashes, `~`, `..`) compare equal.
    pub fn normalized(path: &str) -> String {
        let trimmed = path.trim();
        if trimmed.is_empty() {
            return String::new();
        }
        let expanded = if trimmed == "~" {
            dirs::home_dir().map(|h| h.to_string_lossy().into_owned()).unwrap_or_default()
        } else if let Some(rest) = trimmed.strip_prefix("~/").or_else(|| trimmed.strip_prefix("~\\")) {
            dirs::home_dir().map(|h| h.join(rest).to_string_lossy().into_owned()).unwrap_or_default()
        } else {
            trimmed.to_string()
        };
        if expanded.is_empty() {
            return String::new();
        }
        let p = Path::new(&expanded);
        if !p.is_absolute() {
            return String::new();
        }
        let mut clean = PathBuf::new();
        for comp in p.components() {
            match comp {
                std::path::Component::CurDir => {}
                std::path::Component::ParentDir => {
                    clean.pop();
                }
                other => clean.push(other.as_os_str()),
            }
        }
        let s = clean.to_string_lossy().into_owned();
        if s.len() > 1 && !Self::is_root_path(&s) {
            s.trim_end_matches(['/', '\\']).to_string()
        } else {
            s
        }
    }

    fn is_root_path(path: &str) -> bool {
        if path == "/" || path == "\\" {
            return true;
        }
        let bytes = path.as_bytes();
        bytes.len() == 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/')
    }

    /// Whether two folders refer to the same project: equal path, or two checkouts/worktrees of the same Git repo.
    pub fn is_same_project(a: &str, b: &str) -> bool {
        let lhs = Self::normalized(a);
        let rhs = Self::normalized(b);
        if lhs.is_empty() || rhs.is_empty() {
            return false;
        }
        if super::paths::normalize(&lhs) == super::paths::normalize(&rhs) {
            return true;
        }
        if let (Some(root_a), Some(root_b)) = (Self::root_of(Path::new(&lhs)), Self::root_of(Path::new(&rhs))) {
            return super::paths::normalize(&root_a) == super::paths::normalize(&root_b);
        }
        false
    }

    /// `projects` with an explicitly chosen folder added, or `None` when nothing changes (empty, invalid, root/home,
    /// same project as the session's primary folder or worktree, already listed, or past `LIMIT`).
    pub fn adding_project(folder: &str, own: &str, primary: &str, projects: &[String]) -> Option<Vec<String>> {
        if projects.len() >= Self::LIMIT {
            return None;
        }
        let clean = Self::normalized(folder);
        if clean.is_empty() || Self::is_root_path(&clean) {
            return None;
        }
        if let Some(home) = dirs::home_dir() {
            let home_norm = Self::normalized(&home.to_string_lossy());
            if !home_norm.is_empty() && super::paths::normalize(&clean) == super::paths::normalize(&home_norm) {
                return None;
            }
        }
        if !own.is_empty() && Self::is_same_project(&clean, own) {
            return None;
        }
        if !primary.is_empty() && Self::is_same_project(&clean, primary) {
            return None;
        }
        if projects.iter().any(|p| Self::is_same_project(p, &clean)) {
            return None;
        }
        let mut next = projects.to_vec();
        next.push(clean);
        Some(next)
    }

    /// `projects` with `folder` (or another checkout of the same project) removed, or `None` when it was not listed.
    pub fn removing_project(folder: &str, projects: &[String]) -> Option<Vec<String>> {
        let clean = Self::normalized(folder);
        if clean.is_empty() {
            return None;
        }
        let kept: Vec<String> = projects.iter().filter(|p| !Self::is_same_project(p, &clean)).cloned().collect();
        if kept.len() == projects.len() {
            None
        } else {
            Some(kept)
        }
    }

    /// Deduplicates and validates an initial list of extra projects against the session's primary folder.
    pub fn sanitized(projects: &[String], own: &str, primary: &str) -> Vec<String> {
        let mut result = Vec::new();
        for path in projects {
            if let Some(next) = Self::adding_project(path, own, primary, &result) {
                result = next;
            }
        }
        result
    }

    /// Only directories that currently exist on disk, so a moved or deleted folder never breaks agent CLI flags.
    pub fn existing(projects: &[String]) -> Vec<String> {
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        for raw in projects {
            let path = Self::normalized(raw);
            if path.is_empty() {
                continue;
            }
            let key = super::paths::normalize(&path);
            if !seen.insert(key) {
                continue;
            }
            if Path::new(&path).is_dir() {
                out.push(path);
            }
        }
        out
    }

    /// Symlink-resolved existing directories (needed by macOS Seatbelt / Codex `writableRoots`, e.g. `/var` -> `/private/var`).
    pub fn resolved_paths(projects: &[String]) -> Vec<String> {
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        for path in Self::existing(projects) {
            let resolved = std::fs::canonicalize(&path).map(|p| p.to_string_lossy().into_owned()).unwrap_or(path);
            let key = super::paths::normalize(&resolved);
            if seen.insert(key) {
                out.push(resolved);
            }
        }
        out
    }

    /// Short display label for a project folder (its last path component, or the path itself if empty).
    pub fn project_label(path: &str) -> String {
        let trimmed = path.trim_end_matches(['/', '\\']);
        let leaf = Path::new(trimmed).file_name().and_then(|n| n.to_str()).unwrap_or("").trim();
        if leaf.is_empty() {
            path.to_string()
        } else {
            leaf.to_string()
        }
    }

    /// A note telling the agent which extra projects are attached when they changed since the agent was last told;
    /// `None` when nothing changed (including when a session starts or stays with no extra projects).
    pub fn pending_note(current: &[String], told: Option<&[String]>, primary: &str) -> Option<String> {
        let previous = told.unwrap_or(&[]);
        if current == previous {
            return None;
        }
        let added: Vec<&String> = current.iter().filter(|path| !previous.iter().any(|p| Self::is_same_project(p, path))).collect();
        let removed: Vec<&String> = previous.iter().filter(|path| !current.iter().any(|p| Self::is_same_project(p, path))).collect();
        let mut lines = Vec::new();
        if previous.is_empty() {
            lines.push(format!("This session works across multiple projects. Your working directory is the primary project ({primary})."));
        } else {
            if !added.is_empty() {
                let list = added.iter().map(|p| format!("{} ({p})", Self::project_label(p))).collect::<Vec<_>>().join(", ");
                lines.push(format!("Additional project(s) attached to this session: {list}."));
            }
            if !removed.is_empty() {
                let list = removed.iter().map(|p| format!("{} ({p})", Self::project_label(p))).collect::<Vec<_>>().join(", ");
                lines.push(format!("Additional project(s) removed from this session: {list}."));
            }
        }
        if current.is_empty() {
            lines.push(format!("No additional projects are currently attached; focus on the primary project ({primary})."));
        } else {
            lines.push("Currently attached additional projects (you may read and work across them as needed):".to_string());
            for path in current {
                lines.push(format!("- {}: {path}", Self::project_label(path)));
            }
        }
        Some(lines.join("\n"))
    }

    /// Attaches a projects update note to `text` inside `<nook_context>` without mutating the system prompt.
    pub fn attach_note(note: &str, text: &str) -> String {
        let escaped = note.replace('&', "&amp;").replace('<', "&lt;").replace('"', "&quot;");
        let record = format!("<mode id=\"projects\">\n{escaped}\n</mode>");
        let open = "\n\n<nook_context>\n";
        let close = "\n</nook_context>";
        if let Some(start) = text.find(open) {
            let after_open = start + open.len();
            if let Some(rel_end) = text[after_open..].find(close) {
                let end = after_open + rel_end;
                let mut result = String::with_capacity(text.len() + record.len() + 1);
                result.push_str(&text[..end]);
                result.push('\n');
                result.push_str(&record);
                result.push_str(&text[end..]);
                return result;
            }
        }
        format!("{text}{open}{record}{close}")
    }

    /// Formats `"Nook + monorepo"` or `"Nook + monorepo +2"` when more other projects were edited.
    pub fn label(own: &str, others: &[String], shown: usize) -> String {
        if others.is_empty() || shown == 0 {
            return own.to_string();
        }
        let named: Vec<&str> = others.iter().take(shown).map(String::as_str).collect();
        let rest = others.len().saturating_sub(shown);
        if rest > 0 {
            format!("{own} + {} +{rest}", named.join(" + "))
        } else {
            format!("{own} + {}", named.join(" + "))
        }
    }
}

/// Parsing project sources and creating a new empty Git repository project (`AddProjectSource` on macOS, #1482).
pub struct AddProjectSource;

impl AddProjectSource {
    /// Parses `"owner/repo"`, `"github.com/owner/repo"`, or a GitHub URL into `"https://github.com/owner/repo.git"`.
    pub fn github_url(typed: &str) -> Option<String> {
        let mut text = typed.trim().to_string();
        if text.is_empty() {
            return None;
        }
        if text.starts_with("https://") || text.starts_with("git@") {
            let mut url = CloneLayout::repository_url_from_page(&text);
            if !url.to_ascii_lowercase().contains("github.com") {
                return None;
            }
            if url.starts_with("https://") && !url.ends_with(".git") {
                url.push_str(".git");
            }
            return Some(url);
        }
        for prefix in ["http://", "www.", "github.com/"] {
            if text.len() >= prefix.len() && text[..prefix.len()].eq_ignore_ascii_case(prefix) {
                text = text[prefix.len()..].to_string();
            }
        }
        if let Some(stripped) = text.strip_suffix(".git") {
            text = stripped.to_string();
        }
        let text = text.trim_end_matches('/');
        let parts: Vec<&str> = text.split('/').collect();
        if parts.len() != 2 {
            return None;
        }
        let valid_part = |p: &str| {
            !p.is_empty() && !p.starts_with('.') && p.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        };
        if !parts.iter().all(|p| valid_part(p)) {
            return None;
        }
        Some(format!("https://github.com/{}/{}.git", parts[0], parts[1]))
    }

    /// Cleans a typed project name into a safe single folder name (matching macOS `AddProjectPalette.name`).
    pub fn sanitize_name(typed: &str) -> String {
        let cleaned: String = typed.trim().chars().map(|c| if matches!(c, '/' | '\\' | ':') { '-' } else { c }).collect();
        let trimmed = cleaned.trim().trim_matches('.');
        trimmed.to_string()
    }

    /// Creates `<parent>/<name>` as a new folder with an empty git repository (`git init`).
    pub fn create_project(git: Option<&Git>, parent: &Path, name: &str) -> Result<String, String> {
        let clean = Self::sanitize_name(name);
        if clean.is_empty() {
            return Err(tr("Geef het project een naam.", "Give the project a name.").to_string());
        }
        let target = parent.join(&clean);
        if target.exists() {
            let non_empty = std::fs::read_dir(&target).map(|mut it| it.next().is_some()).unwrap_or(true);
            if non_empty {
                return Err(trf("{name} bestaat al en is niet leeg.", "{name} already exists and is not empty.", &[("name", &clean)]));
            }
        } else {
            std::fs::create_dir_all(&target).map_err(|e| e.to_string())?;
        }
        let folder = target.to_string_lossy().into_owned();
        if let Some(git) = git {
            git.init_repository(&folder).map_err(|e| e.0)?;
        }
        Ok(folder)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    #[test]
    fn parses_github_project_sources() {
        assert_eq!(AddProjectSource::github_url("IAMichan/Nook").as_deref(), Some("https://github.com/IAMichan/Nook.git"));
        assert_eq!(AddProjectSource::github_url("github.com/acme/app.git").as_deref(), Some("https://github.com/acme/app.git"));
        assert_eq!(AddProjectSource::github_url("https://github.com/acme/app/pull/42").as_deref(), Some("https://github.com/acme/app.git"));
        assert_eq!(AddProjectSource::github_url("git@github.com:acme/app.git").as_deref(), Some("git@github.com:acme/app.git"));
        assert!(AddProjectSource::github_url("https://gitlab.com/acme/app").is_none());
        assert!(AddProjectSource::github_url("just-one-part").is_none());
        assert!(AddProjectSource::github_url("acme/..").is_none());
    }

    #[test]
    fn formats_multi_project_labels() {
        assert_eq!(SessionProjects::label("Nook", &[], 1), "Nook");
        assert_eq!(SessionProjects::label("Nook", &["monorepo".into()], 1), "Nook + monorepo");
        assert_eq!(SessionProjects::label("Nook", &["monorepo".into(), "docs".into(), "site".into()], 1), "Nook + monorepo +2");
        let names =
            SessionProjects::names(&["/work/Nook".into(), "/work/monorepo".into(), "/other/monorepo".into(), "/work/docs".into()], "Nook");
        assert_eq!(names, vec!["monorepo", "docs"]);
    }

    #[test]
    fn tracks_edits_in_other_repositories_and_ignores_same_repo_worktrees() {
        let base = std::env::temp_dir().join(format!("nook-sess-proj-{}", Uuid::new_v4()));
        let repo_a = base.join("nook");
        let wt_a = base.join("nook-wt");
        let repo_b = base.join("monorepo");
        let scratch = base.join("loose");
        std::fs::create_dir_all(repo_a.join(".git/worktrees/wt1")).unwrap();
        std::fs::create_dir_all(&wt_a).unwrap();
        let gitdir_target = repo_a.join(".git/worktrees/wt1");
        std::fs::write(wt_a.join(".git"), format!("gitdir: {}\n", gitdir_target.display())).unwrap();
        std::fs::create_dir_all(repo_b.join(".git")).unwrap();
        std::fs::create_dir_all(repo_b.join("src")).unwrap();
        std::fs::create_dir_all(&scratch).unwrap();

        let own = repo_a.to_string_lossy().into_owned();
        // Same repo worktree -> ignored
        let in_wt = wt_a.join("file.rs").to_string_lossy().into_owned();
        assert!(SessionProjects::adding(&in_wt, &own, &[]).is_none());

        // Outside any git repo -> ignored
        let in_scratch = scratch.join("notes.txt").to_string_lossy().into_owned();
        assert!(SessionProjects::adding(&in_scratch, &own, &[]).is_none());

        // Different git repo -> added once
        let in_b = repo_b.join("src/lib.rs").to_string_lossy().into_owned();
        let added = SessionProjects::adding(&in_b, &own, &[]).expect("other repo added");
        assert_eq!(added.len(), 1);
        assert!(added[0].ends_with("monorepo"));
        assert!(SessionProjects::adding(&in_b, &own, &added).is_none());

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn creates_new_project_folder_and_rejects_non_empty_collision() {
        let parent = std::env::temp_dir().join(format!("nook-new-proj-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&parent).unwrap();

        let made = AddProjectSource::create_project(None, &parent, "my/app").unwrap();
        assert!(made.ends_with("my-app"));
        assert!(Path::new(&made).is_dir());

        std::fs::write(Path::new(&made).join("README.md"), "hi").unwrap();
        assert!(AddProjectSource::create_project(None, &parent, "my/app").is_err());

        let _ = std::fs::remove_dir_all(&parent);
    }

    #[test]
    fn adding_and_removing_explicit_extra_projects_enforces_dedupe_primary_root_and_limit() {
        let base = std::env::temp_dir().join(format!("nook-extra-proj-{}", Uuid::new_v4()));
        let primary = base.join("app");
        let worktree = base.join("app-wt");
        let api = base.join("api");
        let web = base.join("web");
        std::fs::create_dir_all(primary.join(".git/worktrees/wt1")).unwrap();
        std::fs::create_dir_all(&worktree).unwrap();
        let wt_gitdir = primary.join(".git/worktrees/wt1").to_string_lossy().into_owned();
        std::fs::write(worktree.join(".git"), format!("gitdir: {wt_gitdir}\n")).unwrap();
        std::fs::create_dir_all(&api).unwrap();
        std::fs::create_dir_all(&web).unwrap();

        let p_str = primary.to_string_lossy().into_owned();
        let wt_str = worktree.to_string_lossy().into_owned();
        let api_str = api.to_string_lossy().into_owned();
        let web_str = web.to_string_lossy().into_owned();

        // Rejects empty, root, primary, and worktree of primary
        assert!(SessionProjects::adding_project("", &wt_str, &p_str, &[]).is_none());
        assert!(SessionProjects::adding_project("/", &wt_str, &p_str, &[]).is_none());
        assert!(SessionProjects::adding_project(&p_str, &wt_str, &p_str, &[]).is_none());
        assert!(SessionProjects::adding_project(&wt_str, &wt_str, &p_str, &[]).is_none());

        // Adds api (normalizing trailing slash), rejects duplicate
        let added = SessionProjects::adding_project(&format!("{api_str}/"), &wt_str, &p_str, &[]).unwrap();
        assert_eq!(added, vec![SessionProjects::normalized(&api_str)]);
        assert!(SessionProjects::adding_project(&api_str, &wt_str, &p_str, &added).is_none());

        // Sanitized dedupes and skips primary
        let sanitized = SessionProjects::sanitized(&[p_str.clone(), api_str.clone(), api_str.clone(), web_str.clone()], &wt_str, &p_str);
        assert_eq!(sanitized.len(), 2);

        // Removing works and returns None when missing
        let removed = SessionProjects::removing_project(&api_str, &sanitized).unwrap();
        assert_eq!(removed.len(), 1);
        assert!(SessionProjects::removing_project(&api_str, &removed).is_none());

        // Enforces LIMIT
        let full: Vec<String> = (0..SessionProjects::LIMIT).map(|i| format!("/tmp/nook-lim-{i}")).collect();
        assert!(SessionProjects::adding_project("/tmp/nook-lim-extra", &wt_str, &p_str, &full).is_none());

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn pending_note_and_attach_note_track_changes_and_merge_envelope() {
        // Empty -> empty produces no note
        assert!(SessionProjects::pending_note(&[], None, "/work/app").is_none());

        // First attach lists projects
        let initial = vec!["/work/api".to_string()];
        let note = SessionProjects::pending_note(&initial, None, "/work/app").unwrap();
        assert!(note.contains("/work/app"));
        assert!(note.contains("- api: /work/api"));

        // Unchanged produces no note
        assert!(SessionProjects::pending_note(&initial, Some(&initial), "/work/app").is_none());

        // Mid-session add + remove describes delta
        let updated = vec!["/work/web".to_string()];
        let delta = SessionProjects::pending_note(&updated, Some(&initial), "/work/app").unwrap();
        assert!(delta.contains("attached"));
        assert!(delta.contains("web (/work/web)"));
        assert!(delta.contains("removed"));
        assert!(delta.contains("api (/work/api)"));

        // Removing all tells agent to focus on primary
        let cleared = SessionProjects::pending_note(&[], Some(&updated), "/work/app").unwrap();
        assert!(cleared.contains("No additional projects"));

        // attach_note appends new envelope or merges into existing one with XML escaping
        let fresh = SessionProjects::attach_note("a < b & \"c\"", "hello");
        assert!(fresh.contains("<nook_context>\n<mode id=\"projects\">\na &lt; b &amp; &quot;c&quot;\n</mode>\n</nook_context>"));

        let existing = "hello\n\n<nook_context>\n<ref kind=\"file\" id=\"a.rs\"/>\n</nook_context>";
        let merged = SessionProjects::attach_note("note", existing);
        assert_eq!(merged.matches("<nook_context>").count(), 1);
        assert!(merged.contains("<ref kind=\"file\" id=\"a.rs\"/>\n<mode id=\"projects\">\nnote\n</mode>\n</nook_context>"));
    }
}
