//! Sessions on another machine, over SSH (`RemoteMachines`, `RemoteLaunch` and `RemoteShell` on the Mac). The agent
//! runs there and speaks over the SSH connection exactly as it does here: Claude Code's stream-json, Codex's app-server
//! and ACP all use stdin and stdout. Only how to reach a machine is kept (`machines.json` in Nook's folder); keys stay
//! in `~/.ssh` and your ssh agent, optional passwords live in `remote_passwords`, git runs over ssh (`Git::on`), and
//! Nook's browser/page tools reach the agent through `remote_bridge`.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use super::command::LaunchSpec;

/// A machine you can reach with `ssh`: an alias from `~/.ssh/config` or `user@host`, with a key from your ssh config,
/// your agent or a key file here.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteMachine {
    #[serde(default = "new_id")]
    pub id: String,
    pub name: String,
    pub host: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    /// A key file for this machine only (`~/.ssh/buildbox_ed25519`); `None` uses your ssh config and agent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity_file: Option<String>,
    /// When a connection test passed or a session started there last.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_at: Option<DateTime<Utc>>,
    /// How often "Automatic" picks this machine (`balance`); `None` is Normal. A level from a newer version reads as
    /// Normal instead of failing the machine.
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "lenient_level")]
    pub balance: Option<super::balance::BalanceLevel>,
    /// The folder here of each project on this computer that ran a session here (project path → folder there): such
    /// a project is shared with this machine, and "Automatic" may start it here.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub project_folders: BTreeMap<String, String>,
    /// Logs in with a password: Nook asks for it before the first session, then keeps it in memory until it quits (or
    /// in the secret store, when you chose that; `remote_passwords`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub password_login: bool,
}

fn lenient_level<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<super::balance::BalanceLevel>, D::Error> {
    let raw = Option::<String>::deserialize(d)?;
    Ok(raw.and_then(|r| serde_json::from_value(serde_json::Value::String(r)).ok()))
}

/// How a project path is kept as a key: trimmed, without a trailing separator.
pub fn project_key(project: &str) -> String {
    let t = project.trim();
    let stripped = t.trim_end_matches(['/', '\\']);
    if stripped.is_empty() {
        t.to_string()
    } else {
        stripped.to_string()
    }
}

impl RemoteMachine {
    /// How often "Automatic" picks this machine.
    pub fn balance_level(&self) -> super::balance::BalanceLevel {
        self.balance.unwrap_or_default()
    }

    /// The project's folder on this machine, when a session of it ran here.
    pub fn folder_for(&self, project: &str) -> Option<&str> {
        let key = project_key(project);
        if key.is_empty() {
            return None;
        }
        self.project_folders.get(&key).map(String::as_str).filter(|f| !f.trim().is_empty())
    }

    /// Keeps `folder` as the project's folder on this machine.
    pub fn remember_folder(&mut self, project: &str, folder: &str) {
        let (key, folder) = (project_key(project), folder.trim());
        if !key.is_empty() && !folder.is_empty() {
            self.project_folders.insert(key, folder.to_string());
        }
    }
}

fn new_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

impl RemoteMachine {
    /// A machine from what you typed: the host trimmed, the name from the host when you gave none, an empty key file
    /// dropped. `Err` with what is wrong, in your language.
    pub fn from_input(id: Option<String>, name: &str, host: &str, port: Option<u16>, identity_file: &str) -> Result<Self, String> {
        let host = host.trim();
        if !is_valid_host(host) {
            return Err(crate::i18n::tr(
                "Dat is geen adres voor ssh. Typ een alias uit je ssh-config of gebruiker@host.",
                "That is not an address for ssh. Type an alias from your ssh config or user@host.",
            )
            .into());
        }
        let key = identity_file.trim();
        if !key.is_empty() && !is_valid_identity_file(key) {
            return Err(crate::i18n::tr(
                "Een sleutelbestand begint met / of ~/ (bijvoorbeeld ~/.ssh/id_ed25519).",
                "A key file starts with / or ~/ (for example ~/.ssh/id_ed25519).",
            )
            .into());
        }
        let name = name.trim();
        Ok(Self {
            id: id.filter(|i| !i.trim().is_empty()).unwrap_or_else(new_id),
            name: if name.is_empty() { suggested_name(host) } else { name.into() },
            host: host.into(),
            port: port.filter(|p| *p != 0 && *p != 22),
            identity_file: (!key.is_empty()).then(|| key.into()),
            last_used_at: None,
            balance: None,
            project_folders: BTreeMap::new(),
            password_login: false,
        })
    }
}

/// Where a session runs on a remote machine. The folder is a path on that machine (`~/code/app` or `/srv/app`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteTarget {
    pub machine_id: String,
    pub name: String,
    pub host: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity_file: Option<String>,
    pub directory: String,
}

impl RemoteTarget {
    pub fn new(machine: &RemoteMachine, directory: &str) -> Self {
        Self {
            machine_id: machine.id.clone(),
            name: machine.name.clone(),
            host: machine.host.clone(),
            port: machine.port,
            identity_file: machine.identity_file.clone(),
            directory: directory.trim().into(),
        }
    }
}

/// The saved machines, in the order you added them.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct RemoteMachines {
    #[serde(default)]
    pub machines: Vec<RemoteMachine>,
    /// This computer's own level for "Automatic"; `None` is Normal.
    #[serde(default, skip_serializing_if = "Option::is_none", rename = "localBalance", deserialize_with = "lenient_level")]
    pub local_balance: Option<super::balance::BalanceLevel>,
}

impl RemoteMachines {
    pub fn file() -> PathBuf {
        crate::paths::support_directory().join("machines.json")
    }

    /// Machine by machine: one that cannot be read is left out; an unreadable file is copied aside first, so the next
    /// save never takes the others with it.
    pub fn load(file: &Path) -> Self {
        let Ok(bytes) = std::fs::read(file) else { return Self::default() };
        #[derive(Deserialize)]
        struct Stored {
            #[serde(default)]
            machines: Vec<serde_json::Value>,
            #[serde(default, rename = "localBalance")]
            local_balance: Option<serde_json::Value>,
        }
        match serde_json::from_slice::<Stored>(&bytes) {
            Ok(s) => Self {
                machines: s.machines.into_iter().filter_map(|v| serde_json::from_value(v).ok()).collect(),
                local_balance: s.local_balance.and_then(|v| serde_json::from_value(v).ok()),
            },
            Err(_) => {
                let _ = std::fs::copy(file, file.with_extension("json.unreadable"));
                Self::default()
            }
        }
    }

    pub fn save_to(&self, file: &Path) -> std::io::Result<()> {
        crate::paths::write_atomic(file, &serde_json::to_vec_pretty(self).unwrap_or_default())
    }

    pub fn find(&self, id: &str) -> Option<&RemoteMachine> {
        self.machines.iter().find(|m| m.id == id)
    }

    /// Finds a machine by name or host (any case), or by its exact id.
    pub fn find_by_reference(&self, wanted: &str) -> Option<&RemoteMachine> {
        let trimmed = wanted.trim();
        if trimmed.is_empty() {
            return None;
        }
        let lower = trimmed.to_lowercase();
        self.machines.iter().find(|m| m.name.to_lowercase() == lower || m.host.to_lowercase() == lower || m.id == trimmed)
    }

    /// Finds a machine with the same host and normalized port (port 22 or 0 counts as default `None`).
    pub fn find_by_host_and_port(&self, host: &str, port: Option<u16>) -> Option<&RemoteMachine> {
        let host = host.trim();
        let port = port.filter(|p| *p != 0 && *p != 22);
        self.machines.iter().find(|m| m.host == host && m.port == port)
    }

    /// Adds a machine, or changes the one with the same id where it is in the list (keeping when it was last used).
    /// An edit from the form keeps what the form does not show: when it was last used, its level and its projects.
    pub fn upsert(&mut self, mut machine: RemoteMachine) {
        if let Some(existing) = self.machines.iter_mut().find(|m| m.id == machine.id) {
            machine.last_used_at = machine.last_used_at.or(existing.last_used_at);
            machine.balance = machine.balance.or(existing.balance);
            if machine.project_folders.is_empty() {
                machine.project_folders = std::mem::take(&mut existing.project_folders);
            }
            *existing = machine;
        } else {
            self.machines.push(machine);
        }
    }

    pub fn remove(&mut self, id: &str) {
        self.machines.retain(|m| m.id != id);
    }

    /// Notes that the machine answered: a connection test passed, or a session started there.
    pub fn mark_used(&mut self, id: &str, at: DateTime<Utc>) {
        if let Some(m) = self.machines.iter_mut().find(|m| m.id == id) {
            m.last_used_at = Some(at);
        }
    }
}

/// An ssh destination: an alias or `user@host`, never something ssh would read as an option.
pub fn is_valid_host(host: &str) -> bool {
    !host.is_empty()
        && host.len() <= 255
        && !host.starts_with('-')
        && host.chars().all(|c| c.is_ascii_alphanumeric() || "@.-_:[]".contains(c))
}

/// The name a machine gets from its address until you give it one: the host without the user and the domain
/// (`me@buildbox.local` → `buildbox`), or an IP address and an alias as they are.
pub fn suggested_name(host: &str) -> String {
    let bare = host.rsplit('@').next().unwrap_or(host);
    if bare.is_empty() {
        return String::new();
    }
    let is_address = bare.contains(':') || bare.split('.').all(|p| p.parse::<u32>().is_ok());
    if is_address {
        bare.into()
    } else {
        bare.split('.').next().unwrap_or(bare).into()
    }
}

/// A key file on this computer: absolute or from your home (`~/.ssh/id_buildbox`), one line.
pub fn is_valid_identity_file(path: &str) -> bool {
    let clean = path.trim();
    !clean.is_empty()
        && clean.len() <= 1024
        && !clean.contains('\n')
        && !clean.contains('\0')
        && (clean.starts_with('/') || clean.starts_with("~/") || is_windows_absolute(clean))
}

fn is_windows_absolute(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() > 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/')
}

/// A folder on the remote machine: absolute, or from its home (`~`, `~/code`).
pub fn is_valid_directory(path: &str) -> bool {
    let clean = path.trim();
    !clean.is_empty()
        && !clean.contains('\n')
        && !clean.contains('\0')
        && (clean.starts_with('/') || clean == "~" || clean.starts_with("~/"))
}

/// The ssh program: Windows' own OpenSSH client when it is there, else `ssh` on `PATH`.
pub fn ssh_program() -> String {
    #[cfg(windows)]
    {
        let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
        let own = Path::new(&root).join(r"System32\OpenSSH\ssh.exe");
        if own.exists() {
            return own.to_string_lossy().into_owned();
        }
    }
    "ssh".into()
}

/// A word for the remote POSIX shell, in single quotes (`CustomAgents.quote` on the Mac).
pub fn quote(word: &str) -> String {
    if !word.is_empty() && word.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:@,+%".contains(c)) {
        return word.into();
    }
    format!("'{}'", word.replace('\'', r"'\''"))
}

/// `~/code/app` stays relative to the remote home: the tilde unquoted, the rest quoted.
pub fn quoted_directory(path: &str) -> String {
    let clean = path.trim();
    if clean == "~" {
        return "~".into();
    }
    if let Some(rest) = clean.strip_prefix("~/") {
        return format!("~/{}", quote(rest));
    }
    quote(clean)
}

/// Without a password ssh never prompts (`BatchMode`), so a missing key fails at once instead of waiting for a prompt
/// nobody sees. The port and key file every call to a machine takes; with its own key file ssh offers only that key.
/// The password Nook has for the target's machine (typed in this run, or kept), if any.
pub fn password_for(target: &RemoteTarget) -> Option<String> {
    super::remote_passwords::RemotePasswords::shared().password(&target.machine_id)
}

/// With a password ssh may ask once, through `SSH_ASKPASS`, so a wrong password fails at once instead of locking the
/// account; without one it never prompts.
pub(crate) fn options(target: &RemoteTarget, password: Option<&str>) -> Vec<String> {
    let mut out: Vec<String> = match password {
        None => ["-T", "-o", "BatchMode=yes"].map(String::from).to_vec(),
        Some(_) => ["-T", "-o", "BatchMode=no", "-o", "NumberOfPasswordPrompts=1"].map(String::from).to_vec(),
    };
    if let Some(port) = target.port {
        out.extend(["-p".into(), port.to_string()]);
    }
    if let Some(key) = target.identity_file.as_deref().map(str::trim).filter(|k| is_valid_identity_file(k)) {
        out.extend(["-i".into(), key.into(), "-o".into(), "IdentitiesOnly=yes".into()]);
    }
    out
}

fn exports(environment: &BTreeMap<String, String>) -> String {
    environment
        .iter()
        .filter(|(k, _)| {
            let mut chars = k.chars();
            chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_') && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
        })
        .map(|(k, v)| format!("export {k}={}; ", quote(v)))
        .collect()
}

/// A per-session bridge token written to `file` (0600) on the remote machine from stdin before the agent starts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteBridgeToken {
    pub value: String,
    pub file: String,
}

/// Reads one line from stdin (the token) and writes it to `file`, 0600 in a 0700 folder, replaced in one step. Runs in
/// `/bin/sh` regardless of the user's login shell so the token is never an argument and is always consumed before the
/// agent reads stdin.
fn token_writer_shell(file: &str) -> String {
    let script = r#"IFS= read -r t; umask 077; d=${1%/*}; mkdir -p "$d" && chmod 700 "$d" && printf '%s\n' "$t" > "$1.$$" && mv -f "$1.$$" "$1"; t=; true"#;
    format!("/bin/sh -c {} nook-token {}", quote(script), quote(file))
}

/// The command line the remote side runs: its login shell, so the agent is found the way your terminal there finds it,
/// in the folder, with the agent's own name in place of a path on this computer.
pub fn command(program: &str, arguments: &[String], directory: &str, environment: &BTreeMap<String, String>) -> String {
    command_with_token(program, arguments, directory, environment, None, false)
}

pub fn command_with_token(
    program: &str,
    arguments: &[String],
    directory: &str,
    environment: &BTreeMap<String, String>,
    token_file: Option<&str>,
    input_from_null: bool,
) -> String {
    let mut agent = std::iter::once(program.to_string()).chain(arguments.iter().cloned()).map(|w| quote(&w)).collect::<Vec<_>>().join(" ");
    if input_from_null {
        agent.push_str(" </dev/null");
    }
    let writer = token_file.map(|f| format!("{}; ", token_writer_shell(f))).unwrap_or_default();
    let inner = format!("{writer}{}cd {} && exec {agent}", exports(environment), quoted_directory(directory));
    format!(r#"exec "${{SHELL:-/bin/sh}}" -lc {}"#, quote(&inner))
}

/// Turns a launch on this computer into the same agent started on the remote machine:
/// `ssh -T … -- host 'exec "$SHELL" -lc "cd … && exec agent …"'`. `program` is the agent's command there (`claude`);
/// `environment` is what goes along (an account folder on this computer means nothing over there, so it stays here).
pub fn wrap(spec: LaunchSpec, target: &RemoteTarget, program: &str, environment: &BTreeMap<String, String>) -> LaunchSpec {
    wrap_with_bridge(spec, target, program, environment, &[], None)
}

/// Same as [`wrap`], with optional ssh forwarding arguments (`-R`) and a bridge token delivered on the first line of
/// stdin so it never appears on the command line.
pub fn wrap_with_bridge(
    spec: LaunchSpec,
    target: &RemoteTarget,
    program: &str,
    environment: &BTreeMap<String, String>,
    forward: &[String],
    token: Option<RemoteBridgeToken>,
) -> LaunchSpec {
    let password = password_for(target);
    let mut arguments = options(target, password.as_deref());
    arguments.extend(["-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=4"].map(String::from));
    arguments.extend(forward.iter().cloned());
    let orig_keeps_input = spec.keeps_input_open;
    let remote_cmd = command_with_token(
        program,
        &spec.arguments,
        &target.directory,
        environment,
        token.as_ref().map(|t| t.file.as_str()),
        token.is_some() && !orig_keeps_input,
    );
    arguments.extend(["--".into(), target.host.clone(), remote_cmd]);
    let (secret_input, keeps_input_open, closes_input_after_start) = match token {
        Some(t) => (Some(format!("{}\n", t.value)), true, !orig_keeps_input),
        None => (None, orig_keeps_input, false),
    };
    LaunchSpec {
        executable: ssh_program(),
        arguments,
        // Only what ssh needs for the password; this computer's account folders stay here.
        extra_environment: super::remote_passwords::askpass_environment(password.as_deref()),
        working_directory: dirs::home_dir().unwrap_or_else(std::env::temp_dir).to_string_lossy().into_owned(),
        initial_input: spec.initial_input,
        keeps_input_open,
        secret_input,
        closes_input_after_start,
    }
}

/// The ssh arguments of the connection test: one login that also lists which of `commands` (the agents' programs) are
/// on the machine's `PATH`, the way a session's login shell would find them. Prints one found command per line.
pub fn check_arguments(target: &RemoteTarget, commands: &[&str]) -> Vec<String> {
    let names: Vec<&str> =
        commands.iter().copied().filter(|c| !c.is_empty() && c.chars().all(|x| x.is_ascii_alphanumeric() || "._-".contains(x))).collect();
    let script = if names.is_empty() {
        "true".to_string()
    } else {
        format!(r#"for c in {}; do command -v "$c" >/dev/null 2>&1 && printf '%s\n' "$c"; done; true"#, names.join(" "))
    };
    let mut arguments = options(target, password_for(target).as_deref());
    arguments.extend(["-o", "ConnectTimeout=10"].map(String::from));
    arguments.extend(["--".into(), target.host.clone(), format!(r#"exec "${{SHELL:-/bin/sh}}" -lc {}"#, quote(&script))]);
    arguments
}

/// The ssh arguments that check the folder there and answer its full path (`cd … && pwd`): `~/code/app` becomes
/// `/home/me/code/app`, which Codex's app-server and ACP agents need as their folder.
pub fn folder_arguments(target: &RemoteTarget) -> Vec<String> {
    let mut arguments = options(target, password_for(target).as_deref());
    arguments.extend(["-o", "ConnectTimeout=10"].map(String::from));
    let line = format!("cd {} && pwd", quoted_directory(&target.directory));
    arguments.extend(["--".into(), target.host.clone(), format!(r#"exec "${{SHELL:-/bin/sh}}" -lc {}"#, quote(&line))]);
    arguments
}

/// What went wrong when running `ssh` once: the exit code (if ssh exited on its own), an actionable error message,
/// and whether the server rejected key auth while offering password authentication.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SshFailure {
    pub status: Option<i32>,
    pub message: String,
    pub needs_password: bool,
}

/// Runs ssh once with `arguments` and waits at most `timeout`: its output, or what went wrong in a line you can act
/// on. Blocks: call it off the interface's thread.
pub fn run_ssh(target: &RemoteTarget, arguments: &[String], timeout: std::time::Duration) -> Result<String, String> {
    run_ssh_detailed(target, arguments, timeout).map_err(|e| e.message)
}

/// Like [`run_ssh`], keeping the exit status and whether the server asked for a password (`add_remote_machine`).
pub fn run_ssh_detailed(target: &RemoteTarget, arguments: &[String], timeout: std::time::Duration) -> Result<String, SshFailure> {
    use std::io::Read;
    let password = password_for(target);
    let mut cmd = std::process::Command::new(ssh_program());
    cmd.envs(super::remote_passwords::askpass_environment(password.as_deref()));
    cmd.args(arguments).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000);
    }
    let mut child = cmd.spawn().map_err(|e| SshFailure {
        status: None,
        message: crate::i18n::trf("ssh starten lukte niet: {e}", "Could not start ssh: {e}", &[("e", &e)]),
        needs_password: false,
    })?;
    let started = std::time::Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() < timeout => std::thread::sleep(std::time::Duration::from_millis(50)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(SshFailure {
                    status: None,
                    message: crate::i18n::tr(
                        "De machine antwoordde niet op tijd. Kijk of hij aanstaat en of het adres klopt.",
                        "The machine did not answer in time. Check that it is on and that the address is right.",
                    )
                    .into(),
                    needs_password: false,
                });
            }
        }
    };
    let mut stdout = String::new();
    let mut stderr = String::new();
    if let Some(mut out) = child.stdout.take() {
        let _ = out.read_to_string(&mut stdout);
    }
    if let Some(mut err) = child.stderr.take() {
        let _ = err.read_to_string(&mut stderr);
    }
    if status.success() {
        Ok(stdout)
    } else if status.code() == Some(255) || stderr.to_lowercase().contains("ssh:") || stderr.contains("Permission denied") {
        Err(SshFailure {
            status: status.code(),
            message: explain_failure(&stderr, password.is_some()),
            needs_password: password.is_none() && needs_password(&stderr),
        })
    } else {
        // ssh got in; the command there failed (a folder that is not there, for one).
        Err(SshFailure {
            status: status.code(),
            message: stderr.lines().map(str::trim).rfind(|l| !l.is_empty()).unwrap_or("").chars().take(300).collect(),
            needs_password: false,
        })
    }
}

/// The ssh arguments for one program on the machine, in `directory` there, with `environment` exported: git and the
/// small shell steps around it (`Git` on a machine). On macOS and Linux one shared connection per machine
/// (ControlMaster) keeps the many small git calls fast; Windows' OpenSSH has no such connection sharing.
pub fn command_arguments(
    target: &RemoteTarget,
    program: &str,
    arguments: &[String],
    directory: Option<&str>,
    environment: &BTreeMap<String, String>,
) -> Vec<String> {
    let mut out = options(target, password_for(target).as_deref());
    out.extend(["-o", "ConnectTimeout=10"].map(String::from));
    if cfg!(unix) {
        out.extend(["-o", "ControlMaster=auto", "-o", "ControlPath=/tmp/nook-ssh-%C", "-o", "ControlPersist=120"].map(String::from));
    }
    let program_line =
        std::iter::once(program.to_string()).chain(arguments.iter().cloned()).map(|w| quote(&w)).collect::<Vec<_>>().join(" ");
    let mut line = format!("{}exec {program_line}", exports(environment));
    if let Some(dir) = directory {
        line = format!("cd {} && {line}", quoted_directory(dir));
    }
    out.extend(["--".into(), target.host.clone(), format!(r#"exec "${{SHELL:-/bin/sh}}" -lc {}"#, quote(&line))]);
    out
}

/// The commands from the test's output, in the order they were asked for.
pub fn found_agents(output: &str, asked: &[&str]) -> Vec<String> {
    let found: std::collections::HashSet<&str> = output.lines().map(str::trim).collect();
    asked.iter().filter(|c| found.contains(*c)).map(|c| c.to_string()).collect()
}

/// The server takes a password and no key got in: worth asking for one.
pub fn needs_password(stderr: &str) -> bool {
    let lower = stderr.to_lowercase();
    lower.contains("permission denied") && (lower.contains("password") || lower.contains("keyboard-interactive"))
}

/// What ssh's error says in a line you can act on: no key let you in, the host key changed or is new, or the
/// machine could not be reached. Anything else is shown as ssh wrote it (its last line, shortened).
/// `with_password`: Nook gave ssh a password, so a refusal means that password is wrong.
pub fn explain_failure(stderr: &str, with_password: bool) -> String {
    let lower = stderr.to_lowercase();
    if lower.contains("permission denied") {
        if with_password {
            return crate::i18n::tr("Het wachtwoord klopt niet.", "The password is not right.").into();
        }
        if needs_password(stderr) {
            return crate::i18n::tr(
                "Deze machine vraagt een wachtwoord. Typ het bij Instellingen › Apparaten › Machines.",
                "This machine asks for a password. Type it in Settings › Devices › Machines.",
            )
            .into();
        }
        return crate::i18n::tr(
            "Geen sleutel kwam binnen. Zet je sleutel in je ssh-agent, kies een sleutelbestand, of log in met een wachtwoord.",
            "No key got in. Add your key to your ssh agent, choose a key file, or log in with a password.",
        )
        .into();
    }
    if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") {
        return crate::i18n::tr(
            "ssh kent deze machine nog niet (of zijn sleutel veranderde). Verbind één keer zelf met ssh in een terminal en probeer het opnieuw.",
            "ssh does not know this machine yet (or its key changed). Connect once yourself with ssh in a terminal and try again.",
        )
        .into();
    }
    if lower.contains("could not resolve hostname") || lower.contains("connection refused") || lower.contains("timed out") {
        return crate::i18n::tr(
            "De machine is niet bereikbaar. Kijk of hij aanstaat en of het adres klopt.",
            "The machine could not be reached. Check that it is on and that the address is right.",
        )
        .into();
    }
    let last = stderr.lines().map(str::trim).rfind(|l| !l.is_empty()).unwrap_or("");
    last.chars().take(300).collect()
}

/// The commands of the agents Nook can run on another machine, to look for there (excluding generic ACP `npx`).
pub fn remote_agent_commands() -> Vec<&'static str> {
    crate::agents::AgentKind::ALL.iter().filter(|k| **k != crate::agents::AgentKind::Acp).map(|k| k.command()).collect()
}

/// The display names of the agents a connection test found, in Nook's order.
pub fn remote_agent_names(found_commands: &[String]) -> Vec<&'static str> {
    crate::agents::AgentKind::ALL
        .iter()
        .filter(|k| **k != crate::agents::AgentKind::Acp && found_commands.iter().any(|c| c == k.command()))
        .map(|k| k.name())
        .collect()
}

/// One-line summary of a saved machine for Nook Chat (`list_remote_machines`).
pub fn format_machine_line(machine: &RemoteMachine, password_unlocked: bool) -> String {
    let host_part = match machine.port {
        Some(p) => format!("host {}:{}", machine.host, p),
        None => format!("host {}", machine.host),
    };
    let mut parts = vec![machine.name.clone(), host_part];
    if let Some(key) = machine.identity_file.as_deref().map(str::trim).filter(|k| !k.is_empty()) {
        parts.push(format!("key {key}"));
    }
    if machine.password_login {
        parts.push(if password_unlocked { "password: unlocked".into() } else { "password: locked (the user types it in Nook)".into() });
    }
    parts.push(match machine.last_used_at {
        Some(at) => format!("last used {}", at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)),
        None => "never used".into(),
    });
    parts.join(" | ")
}

/// Parses and validates `add_remote_machine` tool input into a `RemoteMachine`.
pub fn parse_add_machine_input(input: &serde_json::Value) -> Result<RemoteMachine, String> {
    let host = input.get("host").and_then(serde_json::Value::as_str).map(str::trim).unwrap_or("");
    let port = match input.get("port") {
        None | Some(serde_json::Value::Null) => None,
        Some(v) => {
            let n = v.as_i64().ok_or_else(|| {
                crate::i18n::tr("De poort moet tussen 1 en 65535 liggen.", "The port must be between 1 and 65535.").to_string()
            })?;
            if !(1..=65535).contains(&n) {
                return Err(crate::i18n::tr("De poort moet tussen 1 en 65535 liggen.", "The port must be between 1 and 65535.").into());
            }
            Some(n as u16)
        }
    };
    let key = input.get("identity_file").and_then(serde_json::Value::as_str).map(str::trim).unwrap_or("");
    let raw_name = input.get("name").and_then(serde_json::Value::as_str).map(str::trim).unwrap_or("");
    let name: String = raw_name.chars().take(60).collect();
    RemoteMachine::from_input(None, &name, host, port, key)
}

/// Formats the user- and brain-facing result of `add_remote_machine` after saving and probing the SSH connection.
pub fn format_add_machine_result(machine: &RemoteMachine, added: bool, probe: Result<&[String], &SshFailure>) -> String {
    let opening = if added {
        crate::i18n::trf("{name} ({host}) toegevoegd.", "Added {name} ({host}).", &[("name", &machine.name), ("host", &machine.host)])
    } else {
        crate::i18n::trf(
            "{name} ({host}) stond er al.",
            "{name} ({host}) was already there.",
            &[("name", &machine.name), ("host", &machine.host)],
        )
    };
    let tail = match probe {
        Ok(found) => {
            let names = remote_agent_names(found);
            if names.is_empty() {
                crate::i18n::tr(
                    "De verbinding werkt. Er is geen agent gevonden in de loginshell daar: installeer er een voordat je een sessie start.",
                    "The connection works. No agent was found in the login shell there: install one there before starting a session.",
                )
                .into()
            } else {
                crate::i18n::trf(
                    "De verbinding werkt. Agents daar: {agents}. start_agent_session met machine \"{name}\" start er een sessie op.",
                    "The connection works. Agents there: {agents}. start_agent_session with machine \"{name}\" runs a session on it.",
                    &[("agents", &names.join(", ")), ("name", &machine.name)],
                )
            }
        }
        Err(err) if err.needs_password => crate::i18n::tr(
            "Deze machine logt in met een wachtwoord. Vraag er niet om in de chat: de gebruiker typt het één keer in Nook (Instellingen › Apparaten › Machines, of bij het starten van een sessie op die machine) en kan het bewaren in de systeemkluis.",
            "It logs in with a password. Do not ask for it in the chat: the user types it once in Nook (Settings › Devices › Machines, or when starting a session on it) and can keep it in the secret store.",
        )
        .into(),
        Err(err) => {
            let detail = if err.message.is_empty() {
                let code = err.status.map(|c| c.to_string()).unwrap_or_else(|| "?".into());
                crate::i18n::trf("ssh stopte met code {code}.", "ssh exited with code {code}.", &[("code", &code)])
            } else {
                err.message.clone()
            };
            crate::i18n::trf(
                "De verbindingstest mislukte: {detail} De machine is opgeslagen; zodra ssh vanaf deze computer werkt, kun je hem gebruiken.",
                "The connection test failed: {detail} The machine is saved; once ssh works from this computer, it can be used.",
                &[("detail", &detail)],
            )
        }
    };
    format!("{opening} {tail}")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn machine() -> RemoteMachine {
        RemoteMachine::from_input(Some("m1".into()), "", "me@buildbox.local", Some(2222), "~/.ssh/buildbox").unwrap()
    }

    #[test]
    fn hosts_are_ssh_destinations_never_options() {
        assert!(is_valid_host("buildbox"));
        assert!(is_valid_host("me@10.0.0.4"));
        assert!(is_valid_host("me@[fe80::1]"));
        assert!(!is_valid_host("-oProxyCommand=calc"));
        assert!(!is_valid_host("me@host; rm -rf ~"));
        assert!(!is_valid_host(""));
    }

    #[test]
    fn names_come_from_the_host() {
        assert_eq!(suggested_name("me@buildbox.local"), "buildbox");
        assert_eq!(suggested_name("10.0.0.4"), "10.0.0.4");
        assert_eq!(suggested_name("devbox"), "devbox");
        let m = machine();
        assert_eq!(m.name, "buildbox");
        assert_eq!(m.port, Some(2222));
        assert_eq!(RemoteMachine::from_input(None, "x", "h", Some(22), "").unwrap().port, None, "the default port is not kept");
        assert!(RemoteMachine::from_input(None, "x", "h", None, "id_rsa").is_err(), "a key file is a full path");
    }

    #[test]
    fn folders_on_the_machine() {
        assert!(is_valid_directory("~"));
        assert!(is_valid_directory("~/code/app"));
        assert!(is_valid_directory("/srv/app"));
        assert!(!is_valid_directory("code/app"));
        assert!(!is_valid_directory(""));
        assert_eq!(quoted_directory("~/my app"), "~/'my app'");
        assert_eq!(quoted_directory("/srv/it's"), r"'/srv/it'\''s'");
    }

    #[test]
    fn wraps_the_agent_in_ssh() {
        let target = RemoteTarget::new(&machine(), "~/code/app");
        let spec = LaunchSpec {
            executable: r"C:\Users\me\AppData\Roaming\npm\claude.cmd".into(),
            arguments: vec!["-p".into(), "--output-format".into(), "stream-json".into()],
            extra_environment: [("CLAUDE_CONFIG_DIR".to_string(), r"C:\Users\me\.claude-work".to_string())].into(),
            working_directory: r"C:\code\app".into(),
            initial_input: vec!["{}\n".into()],
            keeps_input_open: true,
            ..Default::default()
        };
        let wrapped = wrap(spec, &target, "claude", &BTreeMap::new());
        assert!(wrapped.executable.ends_with("ssh") || wrapped.executable.ends_with("ssh.exe"));
        assert!(wrapped.extra_environment.is_empty(), "this computer's account folder stays here");
        assert!(wrapped.keeps_input_open);
        assert_eq!(wrapped.initial_input, vec!["{}\n".to_string()]);
        let args = &wrapped.arguments;
        assert!(args.windows(2).any(|w| w == ["-p", "2222"]));
        assert!(args.windows(2).any(|w| w == ["-i", "~/.ssh/buildbox"]));
        assert!(args.windows(2).any(|w| w == ["-o", "BatchMode=yes"]));
        let dash = args.iter().position(|a| a == "--").unwrap();
        assert_eq!(args[dash + 1], "me@buildbox.local");
        assert_eq!(args.len(), dash + 3, "the remote command is one argument");
        let line = &args[dash + 2];
        assert!(line.starts_with(r#"exec "${SHELL:-/bin/sh}" -lc '"#));
        assert!(line.contains("cd ~/code/app && exec claude -p --output-format stream-json"));
        assert!(!line.contains("claude.cmd"));
    }

    #[test]
    fn wraps_with_remote_bridge_token_and_forward() {
        let target = RemoteTarget::new(&machine(), "~/code/app");
        let spec = LaunchSpec {
            executable: "codex".into(),
            arguments: vec!["exec".into()],
            working_directory: "/tmp".into(),
            keeps_input_open: false,
            ..Default::default()
        };
        let forward = super::super::remote_bridge::forward("/h/.nook/b-1.sock", 4321);
        let token = RemoteBridgeToken { value: "super-secret-token".into(), file: "/h/.nook/bridge-tokens/run1".into() };
        let wrapped = wrap_with_bridge(spec, &target, "codex", &BTreeMap::new(), &forward, Some(token));
        assert!(wrapped.keeps_input_open);
        assert!(wrapped.closes_input_after_start);
        assert_eq!(wrapped.secret_input.as_deref(), Some("super-secret-token\n"));
        assert!(wrapped.arguments.windows(2).any(|w| w == ["-R", "/h/.nook/b-1.sock:127.0.0.1:4321"]));
        let cmd = wrapped.arguments.last().unwrap();
        assert!(!cmd.contains("super-secret-token"), "token must never appear on the command line");
        assert!(cmd.contains("nook-token"));
        assert!(cmd.contains("</dev/null"));
    }

    #[test]
    fn exports_only_plain_names() {
        let env: BTreeMap<String, String> =
            [("GOOD_NAME".to_string(), "a b".to_string()), ("bad;name".to_string(), "x".to_string())].into();
        let line = command("agy", &[], "~", &env);
        assert!(line.contains("GOOD_NAME="));
        assert!(!line.contains("bad;name"));
    }

    #[test]
    fn the_test_lists_the_agents_found() {
        let target = RemoteTarget::new(&machine(), "~");
        let args = check_arguments(&target, &["claude", "codex", "evil;cmd"]);
        let last = args.last().unwrap();
        assert!(last.contains("for c in claude codex;"));
        assert!(!last.contains("evil"));
        assert_eq!(found_agents("codex\nclaude\n", &["claude", "codex", "gemini"]), vec!["claude", "codex"]);
    }

    #[test]
    fn keeps_machines_and_survives_a_bad_one() {
        let dir = std::env::temp_dir().join(format!("nook-machines-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("machines.json");
        let mut list = RemoteMachines::default();
        list.upsert(machine());
        list.mark_used("m1", Utc::now());
        list.save_to(&file).unwrap();
        let mut loaded = RemoteMachines::load(&file);
        assert_eq!(loaded.machines.len(), 1);
        assert!(loaded.machines[0].last_used_at.is_some());
        let mut changed = machine();
        changed.name = "Build box".into();
        loaded.upsert(changed);
        assert_eq!(loaded.machines.len(), 1);
        assert_eq!(loaded.machines[0].name, "Build box");
        assert!(loaded.machines[0].last_used_at.is_some(), "an edit keeps when it was last used");
        std::fs::write(&file, r#"{"machines":[{"name":"ok","host":"h"},{"bad":true}]}"#).unwrap();
        let loaded = RemoteMachines::load(&file);
        assert_eq!(loaded.machines.len(), 1);
        assert!(!loaded.machines[0].id.is_empty(), "a missing id gets a new one");
        loaded.find(&loaded.machines[0].id).unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn explains_what_ssh_said() {
        assert!(explain_failure("me@h: Permission denied (publickey).", false).contains("key"));
        assert!(explain_failure("me@h: Permission denied (publickey,password).", false).contains("password"));
        assert!(explain_failure("me@h: Permission denied (publickey,password).", true).contains("not right"));
        assert!(explain_failure("ssh: Could not resolve hostname nope", false).contains("reached"));
        assert_eq!(explain_failure("weird\nlast line\n", false), "last line");
    }

    #[test]
    fn formats_machine_lines_and_finds_by_reference() {
        let mut m = machine();
        assert_eq!(format_machine_line(&m, false), "buildbox | host me@buildbox.local:2222 | key ~/.ssh/buildbox | never used");
        m.password_login = true;
        m.last_used_at = Some(DateTime::parse_from_rfc3339("2026-05-01T12:00:00Z").unwrap().with_timezone(&Utc));
        assert!(format_machine_line(&m, false).contains("password: locked (the user types it in Nook)"));
        assert!(format_machine_line(&m, true).contains("password: unlocked"));
        assert!(format_machine_line(&m, true).contains("last used 2026-05-01T12:00:00Z"));

        let mut list = RemoteMachines::default();
        list.upsert(m.clone());
        assert_eq!(list.find_by_reference("BUILDBOX").map(|x| x.id.as_str()), Some("m1"));
        assert_eq!(list.find_by_reference("ME@BUILDBOX.LOCAL").map(|x| x.id.as_str()), Some("m1"));
        assert_eq!(list.find_by_reference("m1").map(|x| x.id.as_str()), Some("m1"));
        assert!(list.find_by_reference("").is_none());
        assert!(list.find_by_host_and_port("me@buildbox.local", Some(2222)).is_some());
        assert!(list.find_by_host_and_port("me@buildbox.local", None).is_none());
    }

    #[test]
    fn parses_add_machine_input_and_formats_results() {
        crate::i18n::set_language("en");
        let parsed = parse_add_machine_input(&serde_json::json!({
            "host": "me@devbox.local",
            "name": "Dev Box",
            "port": 2200,
            "identity_file": "~/.ssh/id_dev"
        }))
        .unwrap();
        assert_eq!(parsed.name, "Dev Box");
        assert_eq!(parsed.host, "me@devbox.local");
        assert_eq!(parsed.port, Some(2200));
        assert_eq!(parsed.identity_file.as_deref(), Some("~/.ssh/id_dev"));

        let default_port = parse_add_machine_input(&serde_json::json!({"host": "devbox", "port": 22})).unwrap();
        assert_eq!(default_port.port, None);
        assert!(parse_add_machine_input(&serde_json::json!({"host": "devbox", "port": 0})).is_err());
        assert!(parse_add_machine_input(&serde_json::json!({"host": "devbox", "port": 70000})).is_err());
        assert!(parse_add_machine_input(&serde_json::json!({"host": "-bad"})).is_err());

        assert!(!remote_agent_commands().contains(&"npx"), "generic ACP npx is excluded from remote checks");
        assert_eq!(remote_agent_names(&["codex".into(), "claude".into(), "npx".into()]), vec!["Claude Code", "Codex"]);

        let ok_found = format_add_machine_result(&parsed, true, Ok(&["claude".into(), "codex".into()]));
        assert!(ok_found.contains("Added Dev Box (me@devbox.local)."));
        assert!(ok_found.contains("Claude Code, Codex"));
        assert!(ok_found.contains("machine \"Dev Box\""));

        let ok_none = format_add_machine_result(&parsed, false, Ok(&[]));
        assert!(ok_none.contains("Dev Box (me@devbox.local) was already there."));
        assert!(ok_none.contains("No agent was found"));

        let pwd =
            format_add_machine_result(&parsed, true, Err(&SshFailure { status: Some(255), message: String::new(), needs_password: true }));
        assert!(pwd.contains("Do not ask for it in the chat"));

        let failed =
            format_add_machine_result(&parsed, true, Err(&SshFailure { status: Some(255), message: String::new(), needs_password: false }));
        assert!(failed.contains("ssh exited with code 255."));
        assert!(failed.contains("The machine is saved"));
    }
}
