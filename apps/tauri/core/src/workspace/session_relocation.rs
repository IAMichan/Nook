//! Moving a session to another project, and pointing a project whose folder moved at its new place ("Locate folder…").
//! Mirrors `SessionRelocation.swift` on macOS, handling both `/` and `\` separators for cross-platform paths.

use super::models::WorkspaceRun;

/// Trims surrounding whitespace and any trailing path separator (`/` or `\`), matching `settings::clean_project_path`.
pub fn trimmed(path: &str) -> String {
    let clean = path.trim();
    if clean.len() > 1 {
        clean.trim_end_matches(['/', '\\']).to_string()
    } else {
        clean.to_string()
    }
}

/// True when `path` lies strictly inside `root` (matching either `/` or `\` as the boundary separator).
/// Caller passes already-trimmed strings.
fn is_inside(path: &str, root: &str) -> bool {
    if !path.starts_with(root) || path.len() <= root.len() {
        return false;
    }
    matches!(path.as_bytes()[root.len()], b'/' | b'\\')
}

/// `path` with `old` swapped for `new`, when it is `old` itself or lies inside it; `None` for a path elsewhere.
/// Compared without a trailing slash, so `/code/app/` and `/code/app` are the same folder, and `/code/application`
/// is not inside `/code/app`.
pub fn rebased(path: &str, old: &str, new: &str) -> Option<String> {
    let path = trimmed(path);
    let old = trimmed(old);
    let new = trimmed(new);
    if path.is_empty() || old.is_empty() || new.is_empty() || old == new {
        return None;
    }
    if path == old {
        return Some(new);
    }
    if !is_inside(&path, &old) {
        return None;
    }
    Some(format!("{new}{}", &path[old.len()..]))
}

/// The paths of a list (favorites, recent projects, attached projects) re-rooted from `old` to `new`,
/// in their original order, each once.
pub fn rebased_list(paths: &[String], old: &str, new: &str) -> Vec<String> {
    let mut out = Vec::with_capacity(paths.len());
    for path in paths {
        let moved = rebased(path, old, new).unwrap_or_else(|| path.clone());
        if !out.contains(&moved) {
            out.push(moved);
        }
    }
    out
}

/// A local session whose folders lie in `old`, with them pointed at `new`: its project, the folder it works in,
/// its repository, its worktree, and the extra/other projects attached to it. `None` when none of them was in `old`,
/// or for a session on another machine (its folders are paths there, not here).
pub fn relinked_run(run: &WorkspaceRun, old: &str, new: &str) -> Option<WorkspaceRun> {
    if run.remote.is_some() {
        return None;
    }
    let mut copy = run.clone();
    if let Some(p) = rebased(&run.project_path, old, new) {
        copy.project_path = p;
    }
    if let Some(p) = rebased(&run.working_directory, old, new) {
        copy.working_directory = p;
    }
    copy.repo_root = run.repo_root.as_deref().map(|p| rebased(p, old, new).unwrap_or_else(|| p.to_string()));
    copy.worktree_path = run.worktree_path.as_deref().map(|p| rebased(p, old, new).unwrap_or_else(|| p.to_string()));
    copy.extra_projects = rebased_list(&run.extra_projects, old, new);
    copy.other_projects = rebased_list(&run.other_projects, old, new);
    if copy == *run {
        None
    } else {
        Some(copy)
    }
}

/// A session listed under another project: only `project_path` changes, so the agent keeps working in its own
/// folder (or worktree) and its conversation goes on as it was. `None` when it is there already, for a session
/// on another machine, or for an empty path.
pub fn moved_run(run: &WorkspaceRun, to_project: &str) -> Option<WorkspaceRun> {
    let target = trimmed(to_project);
    if run.remote.is_some() || target.is_empty() || trimmed(&run.project_path) == target {
        return None;
    }
    let mut copy = run.clone();
    copy.project_path = target;
    Some(copy)
}

/// The folder "Locate folder…" asks for when a session's folder is gone: its project, when it works in its
/// project's folder or below it (the whole project moved), else the folder it works in.
pub fn missing_root(run: &WorkspaceRun) -> String {
    let project = trimmed(&run.project_path);
    let folder = trimmed(&run.working_directory);
    if !project.is_empty() && (folder == project || is_inside(&folder, &project)) {
        project
    } else {
        folder
    }
}

/// The projects a session can move to: the known project folders, without the one it is in, each once, in their order.
pub fn targets(projects: &[String], current: &str) -> Vec<String> {
    let here = trimmed(current);
    let mut out = Vec::new();
    for project in projects {
        let clean = trimmed(project);
        if !clean.is_empty() && clean != here && !out.contains(&clean) {
            out.push(clean);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::workspace::models::{ExecutionMode, IsolationMode, PermissionPolicy, RunProvider, RunStatus, RunUsage};
    use crate::workspace::remote::RemoteTarget;
    use chrono::Utc;
    use uuid::Uuid;

    fn sample_remote(directory: &str) -> RemoteTarget {
        RemoteTarget {
            machine_id: "m1".into(),
            name: "box".into(),
            host: "box".into(),
            port: None,
            identity_file: None,
            directory: directory.into(),
        }
    }

    fn sample_run(project: &str, folder: Option<&str>, repo: Option<&str>, worktree: Option<&str>) -> WorkspaceRun {
        let now = Utc::now();
        WorkspaceRun {
            id: Uuid::new_v4(),
            title: "t".into(),
            task: "t".into(),
            provider: RunProvider::Claude,
            profile_id: "p".into(),
            model: String::new(),
            resolved_model: None,
            mode: ExecutionMode::Agent,
            permission: PermissionPolicy::AcceptEdits,
            isolation: IsolationMode::Folder,
            project_path: project.into(),
            working_directory: folder.unwrap_or(project).into(),
            repo_root: repo.map(str::to_string),
            branch: None,
            base_branch: None,
            worktree_path: worktree.map(str::to_string),
            instructions: String::new(),
            status: RunStatus::Completed,
            status_detail: None,
            provider_session_id: None,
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
            other_projects: vec![],
            extra_projects: vec![],
            extra_projects_told: None,
            remote: None,
        }
    }

    #[test]
    fn rebased_only_touches_folder_and_descendants() {
        assert_eq!(rebased("/code/app", "/code/app", "/work/app").as_deref(), Some("/work/app"));
        assert_eq!(rebased("/code/app/sub/dir", "/code/app/", "/work/app").as_deref(), Some("/work/app/sub/dir"));
        assert_eq!(rebased("/code/application", "/code/app", "/work/app"), None);
        assert_eq!(rebased("/elsewhere", "/code/app", "/work/app"), None);
        assert_eq!(rebased("/code/app", "/code/app", "/code/app"), None);
        assert_eq!(rebased("", "/code/app", "/work/app"), None);
        // Windows backslash paths
        assert_eq!(rebased(r"C:\code\app\sub", r"C:\code\app\", r"D:\work\app").as_deref(), Some(r"D:\work\app\sub"));
        assert_eq!(rebased(r"C:\code\application", r"C:\code\app", r"D:\work\app"), None);
        assert_eq!(
            rebased_list(&["/code/app".into(), "/work/app".into(), "/other".into(), "/code/app/x".into()], "/code/app", "/work/app"),
            vec!["/work/app", "/other", "/work/app/x"]
        );
    }

    #[test]
    fn relinking_points_every_folder_of_local_session_at_new_place() {
        let mut session = sample_run("/code/app", Some("/code/app/packages/web"), Some("/code/app"), None);
        session.extra_projects = vec!["/code/app/docs".into(), "/other".into()];
        session.other_projects = vec!["/code/app".into()];

        let relinked = relinked_run(&session, "/code/app", "/Users/me/app").expect("relinked");
        assert_eq!(relinked.project_path, "/Users/me/app");
        assert_eq!(relinked.working_directory, "/Users/me/app/packages/web");
        assert_eq!(relinked.repo_root.as_deref(), Some("/Users/me/app"));
        assert_eq!(relinked.extra_projects, vec!["/Users/me/app/docs", "/other"]);
        assert_eq!(relinked.other_projects, vec!["/Users/me/app"]);
        assert_eq!(relinked.id, session.id);

        // Unrelated folder and remote sessions are left alone.
        assert!(relinked_run(&sample_run("/elsewhere", None, None, None), "/code/app", "/Users/me/app").is_none());
        let mut remote = session;
        remote.remote = Some(sample_remote("/code/app"));
        assert!(relinked_run(&remote, "/code/app", "/Users/me/app").is_none());
    }

    #[test]
    fn moving_changes_only_project_path() {
        let session = sample_run("/code/app", Some("/code/app/.nook/worktrees/x"), None, Some("/code/app/.nook/worktrees/x"));
        let moved = moved_run(&session, "/code/site/").expect("moved");
        assert_eq!(moved.project_path, "/code/site");
        assert_eq!(moved.working_directory, session.working_directory);
        assert_eq!(moved.worktree_path, session.worktree_path);
        assert!(moved_run(&session, "/code/app/").is_none());
        assert!(moved_run(&session, "  ").is_none());

        let mut remote = session;
        remote.remote = Some(sample_remote("/code/app"));
        assert!(moved_run(&remote, "/code/site").is_none());
    }

    #[test]
    fn move_targets_leave_out_current_and_duplicates() {
        let known: Vec<String> = ["/a", "/b/", "/a", "", "/c", "/b"].into_iter().map(str::to_string).collect();
        assert_eq!(targets(&known, "/c"), vec!["/a", "/b"]);
    }

    #[test]
    fn missing_root_prefers_project_when_working_dir_is_inside_it() {
        assert_eq!(missing_root(&sample_run("/code/app", Some("/code/app/web"), None, None)), "/code/app");
        assert_eq!(missing_root(&sample_run("/code/app", None, None, None)), "/code/app");
        assert_eq!(missing_root(&sample_run("/code/app", Some("/tmp/scratch"), None, None)), "/tmp/scratch");
    }
}
