//! Finds this computer's project on another machine, at whatever path it has there: picking a machine while a project
//! is open then lands in that project's folder over there, without typing it. One login asks the machine for the folder
//! at the same place under its home and for the folders with the project's name (a few levels deep, hidden folders and
//! Library skipped), each with its git remote; `pick` chooses among them. Not there at all: `clone` puts a clone of
//! the project's repository at the same place under that home. The macOS app does the same (`RemoteFolderFinder`).

use std::path::Path;

use super::remote::{self, RemoteTarget};
use super::source_control::RemoteRepository;

/// What is known about the project on this computer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Project {
    /// The folder's own name ("nook").
    pub name: String,
    /// Its place under this computer's home ("Code/nook", always with `/`), `None` outside the home folder.
    pub relative_path: Option<String>,
    /// Its origin repository ("github.com/owner/nook", lower case), `None` without one.
    pub repository: Option<String>,
    /// The origin URL as git has it, to clone from; `None` without one.
    pub remote_url: Option<String>,
}

/// What the machine said.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Outcome {
    /// The project's folder there ("~/code/nook").
    Found { folder: String },
    /// It answered, and none of its folders is clearly the project. `home`: $HOME there.
    Missing { home: Option<String> },
    /// It did not answer.
    Unreachable,
}

/// A folder the machine reported, with its origin repository key when it is a clone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub path: String,
    pub repository: Option<String>,
}

/// "host/owner/repo" in lower case for a remote URL, so an https and an ssh clone of one repository are the same.
pub fn repository_key(remote_url: Option<&str>) -> Option<String> {
    let url = remote_url?.trim();
    if url.is_empty() {
        return None;
    }
    RemoteRepository::detect(url).map(|r| format!("{}/{}", r.host_name, r.path).to_lowercase())
}

/// The project at `path` on this computer; `None` for a folder that can not be looked for (the home folder or a root).
pub fn project(path: &str, home: &Path, remote_url: Option<&str>) -> Option<Project> {
    let folder = Path::new(path.trim());
    let name = folder.file_name()?.to_string_lossy().into_owned();
    if name.is_empty() || folder == home {
        return None;
    }
    let relative_path = folder
        .strip_prefix(home)
        .ok()
        .map(|rest| rest.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect::<Vec<_>>().join("/"))
        .filter(|rest| !rest.is_empty());
    let remote_url = remote_url.map(str::trim).filter(|u| !u.is_empty()).map(String::from);
    Some(Project { name, relative_path, repository: repository_key(remote_url.as_deref()), remote_url })
}

/// The shell script the machine runs. `$1`: the name, `$2`: the place under the home folder (may be empty). Prints
/// `H<tab>$HOME` first, then `D<tab>folder<tab>origin URL` per folder found. It runs in `sh` on macOS and Linux alike.
pub const SCRIPT: &str = r#"h=$HOME; printf 'H\t%s\n' "$h"
emit() { u=$(git -C "$1" config --get remote.origin.url 2>/dev/null); printf 'D\t%s\t%s\n' "$1" "$u"; }
if [ -n "$2" ] && [ -d "$h/$2" ]; then emit "$h/$2"; fi
find "$h" -maxdepth 5 \( -name '.*' -o -name Library -o -name node_modules -o -name Applications -o -name snap \) -prune -o -type d -iname "$1" -print 2>/dev/null | head -n 40 | while IFS= read -r d; do emit "$d"; done
true"#;

/// The arguments for `SCRIPT`: the name with its wildcard characters escaped, so `find` matches it literally.
pub fn script_arguments(project: &Project) -> [String; 2] {
    let mut name = String::new();
    for c in project.name.chars() {
        if "*?[]\\".contains(c) {
            name.push('\\');
        }
        name.push(c);
    }
    [name, project.relative_path.clone().unwrap_or_default()]
}

/// The ssh arguments that run `SCRIPT` on the machine.
pub fn find_arguments(target: &RemoteTarget, project: &Project) -> Vec<String> {
    let [name, relative] = script_arguments(project);
    let line = format!("sh -c {} nook-find {} {}", remote::quote(SCRIPT), remote::quote(&name), remote::quote(&relative));
    let mut arguments = remote::options(target, remote::password_for(target).as_deref());
    arguments.extend(["-o", "ConnectTimeout=10"].map(String::from));
    arguments.extend(["--".into(), target.host.clone(), format!(r#"exec "${{SHELL:-/bin/sh}}" -lc {}"#, remote::quote(&line))]);
    arguments
}

fn clean(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        path.to_string()
    } else {
        trimmed.to_string()
    }
}

/// The home folder and the candidates from `SCRIPT`'s output, each folder once.
pub fn parse(output: &str) -> (Option<String>, Vec<Candidate>) {
    let mut home = None;
    let mut candidates: Vec<Candidate> = Vec::new();
    for line in output.lines() {
        let fields: Vec<&str> = line.split('\t').collect();
        match fields.as_slice() {
            ["H", h, ..] => home = Some(clean(h)),
            ["D", path, rest @ ..] => {
                let path = clean(path);
                if !path.starts_with('/') || candidates.iter().any(|c| c.path == path) {
                    continue;
                }
                candidates.push(Candidate { path, repository: repository_key(rest.first().copied()) });
            }
            _ => {}
        }
    }
    (home, candidates)
}

fn last_component(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

/// The folder to use there, as "~/…" when it is under that home, or `None` when none is clearly the project:
/// 1. a clone of the same repository (the one at the same place under the home first, then the shortest path);
/// 2. the folder at the same place under the home, unless it is a clone of another repository;
/// 3. the one folder with the project's name that is not a clone of another repository.
///
/// A project without a remote only matches folders without one: which repository a clone holds can not be checked.
pub fn pick(candidates: &[Candidate], project: &Project, home: Option<&str>) -> Option<String> {
    let same_place = match (home, &project.relative_path) {
        (Some(h), Some(rel)) => Some(format!("{}/{}", h.trim_end_matches('/'), rel)),
        _ => None,
    };
    // A clone of another repository is never the project, nor is any clone when the project has no remote to tell which
    // one it is; a folder without a remote may be, when the project has one.
    let possible: Vec<&Candidate> = candidates
        .iter()
        .filter(|c| match &c.repository {
            Some(found) => project.repository.as_ref() == Some(found),
            None => true,
        })
        .collect();
    let clones: Vec<&Candidate> = match &project.repository {
        Some(wanted) => possible.iter().copied().filter(|c| c.repository.as_ref() == Some(wanted)).collect(),
        None => Vec::new(),
    };
    let chosen = if !clones.is_empty() {
        clones
            .iter()
            .copied()
            .find(|c| Some(&c.path) == same_place.as_ref())
            .or_else(|| clones.iter().copied().min_by_key(|c| c.path.len()))
    } else if let Some(place) = possible.iter().copied().find(|c| Some(&c.path) == same_place.as_ref()) {
        Some(place)
    } else {
        let wanted = project.name.to_lowercase();
        let named: Vec<&Candidate> = possible.iter().copied().filter(|c| last_component(&c.path).to_lowercase() == wanted).collect();
        if named.len() == 1 {
            Some(named[0])
        } else {
            None
        }
    };
    chosen.map(|c| shortened(&c.path, home))
}

/// "/home/me/code/app" as "~/code/app" on a machine whose home is /home/me.
pub fn shortened(path: &str, home: Option<&str>) -> String {
    let Some(home) = home.map(|h| h.trim_end_matches('/')).filter(|h| h.starts_with('/') && !h.is_empty()) else {
        return path.to_string();
    };
    if path == home {
        return "~".into();
    }
    match path.strip_prefix(home).and_then(|rest| rest.strip_prefix('/')) {
        Some(rest) => format!("~/{rest}"),
        None => path.to_string(),
    }
}

/// Asks the machine for the project's folder there. Blocking: call off the async runtime.
pub fn find(target: &RemoteTarget, project: &Project) -> Outcome {
    let Ok(output) = remote::run_ssh(target, &find_arguments(target, project), std::time::Duration::from_secs(25)) else {
        return Outcome::Unreachable;
    };
    let (home, candidates) = parse(&output);
    match pick(&candidates, project, home.as_deref()) {
        Some(folder) => Outcome::Found { folder },
        None => Outcome::Missing { home },
    }
}

/// Where a clone goes on a machine whose home is `home`: the same place under it as on this computer, else straight
/// under it by the project's name.
pub fn clone_destination(project: &Project, home: &str) -> String {
    let place = project.relative_path.as_deref().unwrap_or(&project.name);
    format!("{}/{}", home.trim_end_matches('/'), place)
}

/// The URLs to clone from, in order: the project's own, then the https address of the same repository, because a
/// machine often has no SSH key for the forge while a public repository clones over https without one.
pub fn clone_urls(remote_url: &str) -> Vec<String> {
    let mut urls = vec![remote_url.to_string()];
    if !remote_url.starts_with("https://") {
        if let Some(repo) = RemoteRepository::detect(remote_url) {
            let https = format!("{}/{}.git", repo.web_origin, repo.path);
            if https.starts_with("https://") && !urls.contains(&https) {
                urls.push(https);
            }
        }
    }
    urls
}

/// The ssh arguments that clone `url` into `destination` there, git never asking for a password.
pub fn clone_arguments(target: &RemoteTarget, url: &str, destination: &str) -> Vec<String> {
    let line = format!("GIT_TERMINAL_PROMPT=0 exec git clone --quiet {} {}", remote::quote(url), remote::quote(destination));
    let mut arguments = remote::options(target, remote::password_for(target).as_deref());
    arguments.extend(["-o", "ConnectTimeout=10"].map(String::from));
    arguments.extend(["--".into(), target.host.clone(), format!(r#"exec "${{SHELL:-/bin/sh}}" -lc {}"#, remote::quote(&line))]);
    arguments
}

/// Clones the project's repository on the machine into `clone_destination`; the folder there ("~/…") or git's error.
/// Blocking and possibly long (at most ten minutes): call off the async runtime.
pub fn clone(target: &RemoteTarget, project: &Project, home: &str) -> Result<String, String> {
    let url = project.remote_url.as_deref().ok_or_else(String::new)?;
    if home.is_empty() || home == "/" {
        return Err(String::new());
    }
    let destination = clone_destination(project, home);
    let mut message = String::new();
    for url in clone_urls(url) {
        match remote::run_ssh(target, &clone_arguments(target, &url, &destination), std::time::Duration::from_secs(600)) {
            Ok(_) => return Ok(shortened(&destination, Some(home))),
            Err(e) => {
                message = e.chars().take(300).collect();
                // A folder already in the way: another URL would fail the same way.
                if message.contains("already exists") {
                    break;
                }
            }
        }
    }
    Err(message)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn nook() -> Project {
        Project {
            name: "Nook".into(),
            relative_path: Some("IMDigital/Code/Nook".into()),
            repository: Some("github.com/iamichan/nook".into()),
            remote_url: Some("git@github.com:IAMichan/nook.git".into()),
        }
    }

    fn c(path: &str, repository: Option<&str>) -> Candidate {
        Candidate { path: path.into(), repository: repository.map(String::from) }
    }

    #[test]
    fn describes_the_project_by_name_place_and_repository() {
        let home = Path::new("/Users/me");
        assert_eq!(project("/Users/me/IMDigital/Code/Nook", home, Some("git@github.com:IAMichan/nook.git")), Some(nook()));
        assert_eq!(project("/srv/app", home, None).unwrap().relative_path, None);
        assert_eq!(project("/Users/me", home, None), None);
        assert_eq!(project("/", home, None), None);
    }

    #[test]
    fn https_and_ssh_clones_match() {
        assert_eq!(repository_key(Some("https://github.com/IAMichan/nook.git")), repository_key(Some("git@github.com:iamichan/nook")));
        assert_eq!(repository_key(Some("")), None);
    }

    #[test]
    fn another_home_finds_the_clone_elsewhere() {
        let (home, candidates) =
            parse("H\t/home/michan\nD\t/home/michan/src/nook\thttps://github.com/IAMichan/nook.git\nD\t/home/michan/old/Nook\t\n");
        assert_eq!(home.as_deref(), Some("/home/michan"));
        assert_eq!(pick(&candidates, &nook(), home.as_deref()).as_deref(), Some("~/src/nook"));
    }

    #[test]
    fn the_clone_at_the_same_place_wins_then_the_shortest() {
        let home = Some("/Users/michan");
        let mut clones = vec![
            c("/Users/michan/a/b/nook", Some("github.com/iamichan/nook")),
            c("/Users/michan/x/nook", Some("github.com/iamichan/nook")),
        ];
        assert_eq!(pick(&clones, &nook(), home).as_deref(), Some("~/x/nook"));
        clones.push(c("/Users/michan/IMDigital/Code/Nook", Some("github.com/iamichan/nook")));
        assert_eq!(pick(&clones, &nook(), home).as_deref(), Some("~/IMDigital/Code/Nook"));
    }

    #[test]
    fn without_a_clone_the_same_place_or_the_only_named_folder() {
        let home = Some("/Users/michan");
        assert_eq!(
            pick(&[c("/Users/michan/IMDigital/Code/Nook", None), c("/Users/michan/nook", None)], &nook(), home).as_deref(),
            Some("~/IMDigital/Code/Nook")
        );
        assert_eq!(pick(&[c("/Users/michan/work/nook", None)], &nook(), home).as_deref(), Some("~/work/nook"));
        assert_eq!(pick(&[c("/Users/michan/a/nook", None), c("/Users/michan/b/Nook", None)], &nook(), home), None);
    }

    #[test]
    fn a_clone_of_another_repository_is_never_the_project() {
        let home = Some("/Users/michan");
        assert_eq!(pick(&[c("/Users/michan/IMDigital/Code/Nook", Some("github.com/someone/nook"))], &nook(), home), None);
        let mixed = [c("/Users/michan/fork/nook", Some("github.com/someone/nook")), c("/Users/michan/plain/nook", None)];
        assert_eq!(pick(&mixed, &nook(), home).as_deref(), Some("~/plain/nook"));
    }

    #[test]
    fn a_project_without_a_remote_never_takes_a_clone() {
        let local = Project { remote_url: None, repository: None, ..nook() };
        let home = Some("/Users/michan");
        assert_eq!(pick(&[c("/Users/michan/IMDigital/Code/Nook", Some("github.com/someone/nook"))], &local, home), None);
        assert_eq!(
            pick(&[c("/Users/michan/a/nook", Some("github.com/someone/nook")), c("/Users/michan/b/nook", None)], &local, home).as_deref(),
            Some("~/b/nook")
        );
    }

    #[test]
    fn folders_outside_the_home_keep_their_full_path() {
        assert_eq!(shortened("/srv/nook", Some("/home/me")), "/srv/nook");
        assert_eq!(shortened("/home/me", Some("/home/me")), "~");
        assert_eq!(shortened("/home/menot/x", Some("/home/me")), "/home/menot/x");
    }

    #[test]
    fn the_name_is_matched_literally() {
        let p = Project { name: "app[1]*".into(), relative_path: None, repository: None, remote_url: None };
        assert_eq!(script_arguments(&p), [r"app\[1\]\*".to_string(), String::new()]);
    }

    #[test]
    fn a_missing_project_is_cloned_at_the_same_place_under_that_home() {
        assert_eq!(clone_destination(&nook(), "/home/michan/"), "/home/michan/IMDigital/Code/Nook");
        let outside = Project { name: "app".into(), relative_path: None, repository: None, remote_url: None };
        assert_eq!(clone_destination(&outside, "/home/michan"), "/home/michan/app");
    }

    #[test]
    fn an_ssh_remote_also_tries_https() {
        assert_eq!(
            clone_urls("git@github.com:IAMichan/nook.git"),
            ["git@github.com:IAMichan/nook.git", "https://github.com/IAMichan/nook.git"]
        );
        assert_eq!(clone_urls("https://github.com/IAMichan/nook.git"), ["https://github.com/IAMichan/nook.git"]);
    }

    #[cfg(unix)]
    #[test]
    fn the_script_finds_the_folder_in_a_real_shell() {
        let home = std::env::temp_dir().join(format!("nook-finder-{}", std::process::id()));
        for folder in ["code/Nook", ".hidden/nook", "Library/nook"] {
            std::fs::create_dir_all(home.join(folder)).unwrap();
        }
        let output = std::process::Command::new("/bin/sh")
            .args(["-c", SCRIPT, "nook-find", "nook", "IMDigital/Code/Nook"])
            .env_clear()
            .env("HOME", &home)
            .env("PATH", "/usr/bin:/bin")
            .output()
            .unwrap();
        let _ = std::fs::remove_dir_all(&home);
        let (found_home, candidates) = parse(&String::from_utf8_lossy(&output.stdout));
        assert_eq!(candidates.len(), 1, "{candidates:?}");
        assert_eq!(pick(&candidates, &nook(), found_home.as_deref()).as_deref(), Some("~/code/Nook"));
    }
}
