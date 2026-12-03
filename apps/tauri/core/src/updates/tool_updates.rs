//! Keeps the programs Nook installed for you up to date, the way Nook keeps itself (`ToolUpdates` on the Mac): shortly
//! after launch and then once a day, each only when you installed it. GOWA (the WhatsApp gateway) and the ACP agents
//! downloaded from the registry come to their newest release with the same download and checks as installing them;
//! Antigravity comes to the release this Nook pins. Nothing that was not installed is installed, and a check that fails
//! waits for the next one.

use std::future::Future;
use std::path::{Path, PathBuf};
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::workspace::custom_agents::{AcpInstaller, AcpRegistry, CustomAgents, RegistryEntry, RegistryUpdate};

/// Shortly after launch: not while Nook itself is starting.
pub const FIRST_CHECK: Duration = Duration::from_secs(60);
/// How often the clock is looked at; the check itself runs at most once a day.
pub const TICK: Duration = Duration::from_secs(3600);
pub const INTERVAL: chrono::Duration = chrono::Duration::hours(24);

#[derive(Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct State {
    pub last_check: Option<DateTime<Utc>>,
}

fn file() -> PathBuf {
    crate::paths::support_directory().join("tool-updates.json")
}

pub fn load() -> State {
    std::fs::read(file()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

pub fn save(state: &State) {
    if let Ok(bytes) = serde_json::to_vec(state) {
        let _ = crate::paths::write_atomic(&file(), &bytes);
    }
}

/// At most once a day, also across launches (a minute of slack so a tick just before the mark is not skipped).
pub fn due(last: Option<DateTime<Utc>>, now: DateTime<Utc>) -> bool {
    last.is_none_or(|last| now - last >= INTERVAL - chrono::Duration::seconds(60))
}

/// GOWA is updated only when Nook's own copy is the one in use.
pub fn gowa_due(nooks_own: bool, version: &str) -> bool {
    nooks_own && !version.trim().is_empty()
}

/// Antigravity is updated when Nook installed one that is not the pinned release.
pub fn antigravity_due(was_installed: bool, pinned_ready: bool) -> bool {
    was_installed && !pinned_ready
}

/// Moves ACP downloads replaced by an earlier update into `.removing` at launch, before anything runs from them.
pub fn set_aside_stale_acp() {
    set_aside_stale_acp_in(&CustomAgents::file(), &AcpInstaller::root());
}

pub fn set_aside_stale_acp_in(store_path: &Path, root: &Path) {
    let keeping: Vec<String> = CustomAgents::load_from(store_path).into_iter().filter_map(|a| a.installed_at).collect();
    let stale = AcpInstaller::stale_in(&keeping, root);
    AcpInstaller::set_aside_in(&stale, root);
}

/// Deletes ACP downloads previously moved to `.removing` (a whole tree each); meant for a background thread.
pub fn empty_acp_trash() {
    AcpInstaller::empty_trash();
}

pub fn empty_acp_trash_in(root: &Path) {
    AcpInstaller::empty_trash_in(root);
}

/// Brings each ACP agent installed from the registry to the registry's newest version (runner command or binary
/// download). Returns how many agents were updated.
pub async fn update_acp_agents() -> usize {
    let store = CustomAgents::file();
    if !CustomAgents::load_from(&store).iter().any(|a| a.registry_id.is_some()) {
        return 0;
    }
    let Ok(entries) = AcpRegistry::fetch().await else {
        return 0;
    };
    update_acp_agents_in(&store, &entries, |entry| async move { AcpInstaller::install(&entry).await }).await
}

pub async fn update_acp_agents_in<F, Fut>(store_path: &Path, entries: &[RegistryEntry], mut install: F) -> usize
where
    F: FnMut(RegistryEntry) -> Fut,
    Fut: Future<Output = Result<String, String>>,
{
    let agents: Vec<_> = CustomAgents::load_from(store_path).into_iter().filter(|a| a.registry_id.is_some()).collect();
    if agents.is_empty() {
        return 0;
    }
    let mut updated_count = 0;
    for agent in agents {
        let updated = match AcpRegistry::update_for(&agent, entries) {
            RegistryUpdate::None => continue,
            RegistryUpdate::Runner(runner) => runner,
            RegistryUpdate::Download(entry) => {
                let Ok(folder) = install(entry.clone()).await else {
                    continue;
                };
                let Some(mut downloaded) = AcpRegistry::agent_from_installed(&entry, &folder, &agent.profile_id) else {
                    continue;
                };
                downloaded.name = agent.name.clone();
                downloaded
            }
        };
        if CustomAgents::upsert_in(store_path, updated.clone()).is_ok() {
            let version = updated.version.as_deref().unwrap_or("");
            log::info!("Updated the ACP agent {} to {version}", updated.name);
            updated_count += 1;
        }
    }
    updated_count
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;
    use crate::workspace::custom_agents::{CustomAgent, RegistryBinary};

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nook-tool-updates-{tag}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn runner_entry(id: &str, name: &str, version: &str, package: &str) -> RegistryEntry {
        RegistryEntry {
            id: id.into(),
            name: name.into(),
            version: version.into(),
            description: String::new(),
            website: None,
            command: Some("npx".into()),
            arguments: vec!["-y".into(), package.into()],
            environment: BTreeMap::new(),
            binary: None,
            supported: true,
        }
    }

    fn binary_entry(id: &str, name: &str, version: &str) -> RegistryEntry {
        RegistryEntry {
            id: id.into(),
            name: name.into(),
            version: version.into(),
            description: String::new(),
            website: None,
            command: None,
            arguments: vec![],
            environment: BTreeMap::new(),
            binary: Some(RegistryBinary {
                archive: format!("https://example.com/{id}-{version}.zip"),
                command: "./bin/agent".into(),
                arguments: vec!["--acp".into()],
                environment: BTreeMap::new(),
                sha256: "a".repeat(64),
            }),
            supported: true,
        }
    }

    #[test]
    fn checks_once_a_day() {
        let now = Utc::now();
        assert!(due(None, now));
        assert!(!due(Some(now - chrono::Duration::hours(3)), now));
        assert!(due(Some(now - chrono::Duration::hours(24)), now));
        assert!(due(Some(now - chrono::Duration::seconds(24 * 3600 - 30)), now));
    }

    #[test]
    fn only_what_was_installed_is_updated() {
        assert!(gowa_due(true, "v8.1.0"));
        assert!(!gowa_due(false, "v8.1.0"));
        assert!(!gowa_due(true, ""));
        assert!(antigravity_due(true, false));
        assert!(!antigravity_due(false, false));
        assert!(!antigravity_due(true, true));
    }

    #[test]
    fn state_reads_an_empty_file() {
        assert_eq!(serde_json::from_str::<State>("{}").unwrap(), State { last_check: None });
    }

    #[tokio::test]
    async fn updates_runner_and_downloaded_acp_agents_and_preserves_names() {
        let dir = temp_dir("acp-update");
        let store = dir.join("custom-acp-agents.json");
        let root = dir.join("acp-agents");
        let old_folder = root.join("alpha").join("1.0.0");
        let new_folder = root.join("alpha").join("1.2.0");
        std::fs::create_dir_all(&old_folder).unwrap();
        std::fs::create_dir_all(&new_folder).unwrap();

        let agents = vec![
            CustomAgent {
                profile_id: "acp-kiro".into(),
                name: "My Kiro".into(),
                registry_id: Some("kiro".into()),
                version: Some("1.0.0".into()),
                command: "npx".into(),
                arguments: vec!["-y".into(), "@kiro/acp@1.0.0".into()],
                environment: BTreeMap::new(),
                installed_at: None,
            },
            CustomAgent {
                profile_id: "acp-alpha".into(),
                name: "Custom Alpha".into(),
                registry_id: Some("alpha".into()),
                version: Some("1.0.0".into()),
                command: old_folder.join("bin/agent").to_string_lossy().into_owned(),
                arguments: vec!["--acp".into()],
                environment: BTreeMap::new(),
                installed_at: Some(old_folder.to_string_lossy().into_owned()),
            },
            CustomAgent {
                profile_id: "acp-manual".into(),
                name: "Manual".into(),
                registry_id: None,
                version: None,
                command: "my-agent".into(),
                arguments: vec![],
                environment: BTreeMap::new(),
                installed_at: None,
            },
        ];
        CustomAgents::save_to(&store, &agents).unwrap();

        let entries = vec![runner_entry("kiro", "Kiro", "1.1.0", "@kiro/acp@1.1.0"), binary_entry("alpha", "Alpha", "1.2.0")];
        let dest = new_folder.to_string_lossy().into_owned();
        let count = update_acp_agents_in(&store, &entries, move |_| {
            let dest = dest.clone();
            async move { Ok(dest) }
        })
        .await;
        assert_eq!(count, 2);

        let loaded = CustomAgents::load_from(&store);
        let kiro = loaded.iter().find(|a| a.profile_id == "acp-kiro").unwrap();
        assert_eq!(kiro.name, "My Kiro");
        assert_eq!(kiro.version.as_deref(), Some("1.1.0"));
        assert_eq!(kiro.arguments, vec!["-y", "@kiro/acp@1.1.0"]);

        let alpha = loaded.iter().find(|a| a.profile_id == "acp-alpha").unwrap();
        assert_eq!(alpha.name, "Custom Alpha");
        assert_eq!(alpha.version.as_deref(), Some("1.2.0"));
        assert_eq!(alpha.installed_at.as_deref(), Some(new_folder.to_string_lossy().as_ref()));

        let manual = loaded.iter().find(|a| a.profile_id == "acp-manual").unwrap();
        assert_eq!(manual.command, "my-agent");

        // Old binary folder stays in place until next launch cleanup moves it aside and empties trash.
        assert!(old_folder.exists());
        set_aside_stale_acp_in(&store, &root);
        assert!(!old_folder.exists());
        assert!(new_folder.exists());
        assert!(AcpInstaller::trash(&root).exists());
        empty_acp_trash_in(&root);
        assert!(!AcpInstaller::trash(&root).exists());
        assert!(new_folder.exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn skips_up_to_date_and_failed_download_acp_agents() {
        let dir = temp_dir("acp-skip");
        let store = dir.join("custom-acp-agents.json");
        let agents = vec![
            CustomAgent {
                profile_id: "acp-current".into(),
                name: "Current".into(),
                registry_id: Some("current".into()),
                version: Some("2.0.0".into()),
                command: "npx".into(),
                arguments: vec!["-y".into(), "@current/acp@2.0.0".into()],
                environment: BTreeMap::new(),
                installed_at: None,
            },
            CustomAgent {
                profile_id: "acp-failing".into(),
                name: "Failing".into(),
                registry_id: Some("failing".into()),
                version: Some("1.0.0".into()),
                command: "/tmp/old/bin/agent".into(),
                arguments: vec!["--acp".into()],
                environment: BTreeMap::new(),
                installed_at: Some("/tmp/old".into()),
            },
        ];
        CustomAgents::save_to(&store, &agents).unwrap();

        let entries = vec![runner_entry("current", "Current", "2.0.0", "@current/acp@2.0.0"), binary_entry("failing", "Failing", "1.5.0")];
        let count = update_acp_agents_in(&store, &entries, |_| async { Err("offline".into()) }).await;
        assert_eq!(count, 0);

        let loaded = CustomAgents::load_from(&store);
        assert_eq!(loaded.iter().find(|a| a.profile_id == "acp-failing").unwrap().version.as_deref(), Some("1.0.0"));

        let _ = std::fs::remove_dir_all(&dir);
    }
}
