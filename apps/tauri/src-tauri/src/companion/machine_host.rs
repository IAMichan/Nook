//! This computer as a machine for another computer's sessions (`nook_core::companion::machine`), reached through Nook:
//! no Tailscale, no open port, no SSH configuration by hand.
//!
//! Windows: the sessions run in WSL (Nook's agents expect a POSIX shell there, as t3code runs its WSL backend). Every
//! tunnel starts its own `sshd -i` in the distro as root: SSH over the tunnel's stdin and stdout, so nothing listens on
//! any port, and WSL runs as long as a session does. Setting up installs WSL when it is missing (the user restarts and
//! makes their Linux user once), and the SSH server, git and Perl in the distro.
//!
//! Linux: the tunnel goes to this computer's own SSH server (`127.0.0.1:22`); setting it up is the user's
//! (`sudo apt install openssh-server`), as Nook will not ask for root.
#![cfg_attr(not(any(windows, target_os = "linux")), allow(dead_code))]

use nook_core::companion::models::MachineDigest;
use nook_core::companion::server::MachineHost;
use serde::Serialize;

/// What is missing, as `MachineDigest::message` and as the error of `set_up`: codes both Nook apps put in words. Each
/// platform uses its own (Windows the WSL ones, Linux `SSH_SERVER`).
#[allow(dead_code)]
pub mod missing {
    /// Windows: WSL has no Linux distribution yet.
    pub const WSL: &str = "wsl";
    /// Windows: the distribution has no user of its own yet (open it once).
    pub const LINUX_USER: &str = "linuxUser";
    /// Windows: the SSH server is not installed in WSL yet (Set up installs it).
    pub const SSH_IN_WSL: &str = "sshInWsl";
    /// Linux: no SSH server listens on this computer.
    pub const SSH_SERVER: &str = "sshServer";
    /// Windows: the WSL installation started; restart, make the Linux user, then set up again.
    pub const WSL_INSTALLING: &str = "wslInstalling";
    /// Windows did not start the WSL installation.
    pub const WSL_INSTALL_FAILED: &str = "wslInstallFailed";
}

/// The coding agents looked for there, by the commands their CLIs install.
const AGENTS: &[&str] = &["claude", "codex", "gemini", "opencode", "cursor-agent", "grok", "agy"];

/// What Settings shows for this computer as a machine.
#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MachineStatus {
    /// This platform can be a machine (Windows, Linux).
    pub supported: bool,
    /// Windows: WSL is installed and has a Linux distribution with a user.
    pub wsl: bool,
    /// The distribution sessions run in (Windows).
    pub distro: Option<String>,
    #[serde(flatten)]
    pub digest: MachineDigest,
}

/// Whether an SSH public key line is one OpenSSH reads: a known type, base64, an optional comment, one line.
pub fn valid_public_key(line: &str) -> bool {
    let line = line.trim();
    let mut parts = line.split_whitespace();
    let (Some(kind), Some(body)) = (parts.next(), parts.next()) else { return false };
    let known = matches!(kind, "ssh-ed25519" | "ssh-rsa" | "ecdsa-sha2-nistp256" | "ecdsa-sha2-nistp384" | "ecdsa-sha2-nistp521")
        || kind.starts_with("sk-");
    known
        && line.len() <= 8192
        && !line.contains(['\n', '\r', '\0', '\'', '"', '`', '$', '\\'])
        && body.len() >= 16
        && body.chars().all(|c| c.is_ascii_alphanumeric() || "+/=".contains(c))
}

/// The script that adds `$1` to the user's `authorized_keys` once.
const AUTHORIZE: &str = r#"umask 077; mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/authorized_keys" && chmod 700 "$HOME/.ssh" && chmod 600 "$HOME/.ssh/authorized_keys" && (grep -qxF "$1" "$HOME/.ssh/authorized_keys" || printf '%s\n' "$1" >> "$HOME/.ssh/authorized_keys")"#;

/// Prints which of `AGENTS` this shell finds, one per line. nvm is loaded when it is there (Ubuntu's `.bashrc` stops
/// before its lines in a shell that is not interactive). A command found under `/mnt/` is the Windows one that WSL
/// sees through the Windows `PATH`: sessions come in over SSH without that `PATH`, so it does not count. No single
/// quotes: [`agent_script`] puts it in some.
fn agent_check() -> String {
    format!(
        r#"[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1; for c in {}; do p=$(command -v "$c" 2>/dev/null) && case "$p" in /mnt/*) ;; *) printf "%s\n" "$c";; esac; done; true"#,
        AGENTS.join(" ")
    )
}

/// [`agent_check`] in the user's login shell, where their `PATH` is.
fn agent_script() -> String {
    format!(r#"exec "${{SHELL:-/bin/sh}}" -lc '{}'"#, agent_check())
}

/// Distributions that belong to a container tool, not to the user: sessions never run there.
#[cfg_attr(not(windows), allow(dead_code))]
fn tool_distro(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    ["docker-desktop", "rancher-desktop", "podman-machine", "podman-"].iter().any(|p| name.starts_with(p))
}

/// The distribution sessions run in, from `wsl --list --verbose`: the default one (marked `*`), else the first that is
/// not a container tool's. `wsl --list --quiet` does not say which is the default, so a distribution installed later
/// could take over and the Mac's key (added in the first one) would no longer log in.
#[cfg_attr(not(windows), allow(dead_code))]
fn pick_distro(verbose: &str) -> Option<String> {
    let mut first = None;
    for line in verbose.lines().skip(1) {
        let line = line.replace('\0', "");
        let line = line.trim();
        let (default, rest) = match line.strip_prefix('*') {
            Some(rest) => (true, rest.trim_start()),
            None => (false, line),
        };
        let Some(name) = rest.split_whitespace().next() else { continue };
        if tool_distro(name) {
            continue;
        }
        if default {
            return Some(name.to_string());
        }
        first.get_or_insert_with(|| name.to_string());
    }
    first
}

fn lines(text: &str) -> Vec<String> {
    text.lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect()
}

/// The machine for this platform, if it can be one.
pub fn host() -> Option<std::sync::Arc<dyn MachineHost>> {
    #[cfg(any(windows, target_os = "linux"))]
    {
        Some(std::sync::Arc::new(imp::Host))
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        None
    }
}

/// How this computer is as a machine now. Runs processes: call off the main thread.
pub fn status() -> MachineStatus {
    #[cfg(any(windows, target_os = "linux"))]
    {
        imp::status()
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        MachineStatus::default()
    }
}

/// Sets this computer up as a machine, as far as Nook can; the status after, or what the user has to do.
pub fn set_up() -> Result<MachineStatus, String> {
    #[cfg(any(windows, target_os = "linux"))]
    {
        imp::set_up()
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        Err("This computer cannot be a machine.".into())
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use nook_core::companion::server::{BoxFuture, TunnelIo};
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    pub struct Host;

    /// `wsl.exe` with UTF-8 output (it writes UTF-16 otherwise) and no console window.
    fn wsl() -> Command {
        let mut c = Command::new("wsl.exe");
        c.env("WSL_UTF8", "1").creation_flags(CREATE_NO_WINDOW).stdin(Stdio::null());
        c
    }

    /// How long a quick question to WSL may take. A cold start of the WSL VM takes a few seconds; a `wsl.exe` that
    /// hangs (it does, after sleep or with a stuck WSL service) is stopped instead of keeping Settings or the Mac's
    /// tunnel waiting forever.
    const QUICK: std::time::Duration = std::time::Duration::from_secs(20);
    /// Installing the SSH server: a package download.
    const PROVISION_LIMIT: std::time::Duration = std::time::Duration::from_secs(15 * 60);

    /// Runs `c` to the end within `limit`; a process still running then is killed (with what it started).
    fn run_within(mut c: Command, limit: std::time::Duration) -> std::io::Result<std::process::Output> {
        c.stdout(Stdio::piped()).stderr(Stdio::piped());
        let child = c.spawn()?;
        let pid = child.id();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(child.wait_with_output());
        });
        match rx.recv_timeout(limit) {
            Ok(out) => out,
            Err(_) => {
                let _ = Command::new("taskkill")
                    .args(["/PID", &pid.to_string(), "/T", "/F"])
                    .creation_flags(CREATE_NO_WINDOW)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
                Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "WSL did not answer in time."))
            }
        }
    }

    fn output(c: Command) -> Option<String> {
        let out = run_within(c, QUICK).ok()?;
        out.status.success().then(|| String::from_utf8_lossy(&out.stdout).replace('\0', ""))
    }

    /// The distribution sessions run in (`pick_distro`): the default one, never a container tool's.
    pub fn distro() -> Option<String> {
        let mut c = wsl();
        c.args(["--list", "--verbose"]);
        super::pick_distro(&output(c)?)
    }

    /// A program in `distro` as `user` (its default user when none), without a shell in between.
    fn run(distro: &str, user: Option<&str>, args: &[&str]) -> Option<String> {
        let mut c = wsl();
        c.args(["-d", distro]);
        if let Some(user) = user {
            c.args(["-u", user]);
        }
        c.arg("--exec").args(args);
        output(c)
    }

    fn digest(distro: &str) -> MachineDigest {
        let user = run(distro, None, &["id", "-un"]).map(|u| u.trim().to_string()).unwrap_or_default();
        let ready = run(distro, Some("root"), &["test", "-x", "/usr/sbin/sshd"]).is_some();
        let agents = run(distro, None, &["/bin/sh", "-c", &agent_script()]).map(|o| lines(&o)).unwrap_or_default();
        let message = if user.is_empty() || user == "root" {
            Some(missing::LINUX_USER.into())
        } else if !ready {
            Some(missing::SSH_IN_WSL.into())
        } else {
            None
        };
        MachineDigest { user, ready: ready && message.is_none(), agents, message }
    }

    pub fn status() -> MachineStatus {
        match distro() {
            Some(d) => MachineStatus { supported: true, wsl: true, digest: digest(&d), distro: Some(d) },
            None => MachineStatus {
                supported: true,
                digest: MachineDigest { message: Some(missing::WSL.into()), ..Default::default() },
                ..Default::default()
            },
        }
    }

    /// The SSH server, git and Perl (for Nook's tools there), host keys made once. A fresh SSH server does not listen on
    /// a port of its own: Nook starts it per tunnel. One that was there before is left as it was.
    const PROVISION: &str = r#"set -e
fresh=0; [ -x /usr/sbin/sshd ] || fresh=1
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq openssh-server git perl >/dev/null
elif command -v dnf >/dev/null 2>&1; then
  dnf install -y -q openssh-server git perl
elif command -v zypper >/dev/null 2>&1; then
  zypper --non-interactive install openssh git perl
elif command -v pacman >/dev/null 2>&1; then
  pacman -Sy --noconfirm --needed openssh git perl
else
  echo "No package manager Nook knows in this distribution." >&2; exit 1
fi
ssh-keygen -A >/dev/null
mkdir -p /run/sshd
if [ "$fresh" = 1 ] && command -v systemctl >/dev/null 2>&1; then
  systemctl disable --now ssh.service ssh.socket sshd.service >/dev/null 2>&1 || true
fi
"#;

    pub fn set_up() -> Result<MachineStatus, String> {
        let Some(distro) = distro() else {
            // Installing WSL needs an administrator and a restart: Windows asks, and the user makes a Linux user after.
            let started = Command::new("powershell.exe")
                .args(["-NoProfile", "-Command", "Start-Process -FilePath wsl.exe -ArgumentList '--install','-d','Ubuntu' -Verb RunAs"])
                .creation_flags(CREATE_NO_WINDOW)
                .status()
                .map_err(|e| e.to_string())?;
            if !started.success() {
                return Err(missing::WSL_INSTALL_FAILED.into());
            }
            return Err(missing::WSL_INSTALLING.into());
        };
        let mut c = wsl();
        c.args(["-d", &distro, "-u", "root", "--exec", "/bin/sh", "-c", PROVISION]);
        let out = run_within(c, PROVISION_LIMIT).map_err(|e| e.to_string())?;
        if !out.status.success() {
            let why = String::from_utf8_lossy(&out.stderr).replace('\0', "");
            let why = why.trim();
            return Err(if why.is_empty() { "Installing the SSH server in WSL failed.".into() } else { why.to_string() });
        }
        Ok(status())
    }

    impl MachineHost for Host {
        fn describe(&self, ssh_key: Option<String>) -> BoxFuture<'_, MachineDigest> {
            Box::pin(async move {
                tokio::task::spawn_blocking(move || {
                    let Some(distro) = distro() else {
                        return MachineDigest { message: Some(missing::WSL.into()), ..Default::default() };
                    };
                    if let Some(key) = ssh_key.filter(|k| valid_public_key(k)) {
                        let _ = run(&distro, None, &["/bin/sh", "-c", AUTHORIZE, "nook-authorize", key.trim()]);
                    }
                    digest(&distro)
                })
                .await
                .unwrap_or_default()
            })
        }

        fn open(&self) -> BoxFuture<'_, std::io::Result<Box<dyn TunnelIo>>> {
            Box::pin(async {
                let distro = tokio::task::spawn_blocking(distro)
                    .await
                    .ok()
                    .flatten()
                    .ok_or_else(|| std::io::Error::other("WSL is not set up on this PC."))?;
                let mut child = tokio::process::Command::new("wsl.exe")
                    .args(["-d", &distro, "-u", "root", "--exec", "/bin/sh", "-c", "mkdir -p /run/sshd && exec /usr/sbin/sshd -i"])
                    .creation_flags(CREATE_NO_WINDOW)
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .kill_on_drop(true)
                    .spawn()?;
                let (Some(input), Some(output)) = (child.stdin.take(), child.stdout.take()) else {
                    return Err(std::io::Error::other("The SSH server did not start."));
                };
                Ok(Box::new(super::ChildPipe { _child: child, io: tokio::io::join(output, input) }) as Box<dyn TunnelIo>)
            })
        }
    }
}

#[cfg(target_os = "linux")]
mod imp {
    use super::*;
    use nook_core::companion::server::{BoxFuture, TunnelIo};
    use std::process::{Command, Stdio};

    pub struct Host;

    const SSH: &str = "127.0.0.1:22";

    fn user() -> String {
        Command::new("id").arg("-un").output().ok().map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default()
    }

    fn digest() -> MachineDigest {
        let ready = std::net::TcpStream::connect_timeout(&SSH.parse().expect("an address"), std::time::Duration::from_secs(2)).is_ok();
        let agents = Command::new("/bin/sh")
            .args(["-c", &agent_script()])
            .stdin(Stdio::null())
            .output()
            .ok()
            .map(|o| lines(&String::from_utf8_lossy(&o.stdout)))
            .unwrap_or_default();
        MachineDigest { user: user(), ready, agents, message: (!ready).then(|| missing::SSH_SERVER.into()) }
    }

    pub fn status() -> MachineStatus {
        MachineStatus { supported: true, digest: digest(), ..Default::default() }
    }

    pub fn set_up() -> Result<MachineStatus, String> {
        let status = status();
        match &status.digest.message {
            Some(m) if !status.digest.ready => Err(m.clone()),
            _ => Ok(status),
        }
    }

    impl MachineHost for Host {
        fn describe(&self, ssh_key: Option<String>) -> BoxFuture<'_, MachineDigest> {
            Box::pin(async move {
                tokio::task::spawn_blocking(move || {
                    if let Some(key) = ssh_key.filter(|k| valid_public_key(k)) {
                        let _ = Command::new("/bin/sh").args(["-c", AUTHORIZE, "nook-authorize", key.trim()]).stdin(Stdio::null()).status();
                    }
                    digest()
                })
                .await
                .unwrap_or_default()
            })
        }

        fn open(&self) -> BoxFuture<'_, std::io::Result<Box<dyn TunnelIo>>> {
            Box::pin(async { Ok(Box::new(tokio::net::TcpStream::connect(SSH).await?) as Box<dyn TunnelIo>) })
        }
    }
}

/// A child process's output and input as one stream; the process ends with it.
#[cfg(windows)]
struct ChildPipe {
    _child: tokio::process::Child,
    io: tokio::io::Join<tokio::process::ChildStdout, tokio::process::ChildStdin>,
}

#[cfg(windows)]
impl tokio::io::AsyncRead for ChildPipe {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

#[cfg(windows)]
impl tokio::io::AsyncWrite for ChildPipe {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        std::pin::Pin::new(&mut self.io).poll_write(cx, buf)
    }
    fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.io).poll_flush(cx)
    }
    fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.io).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_plain_public_keys_go_in() {
        assert!(valid_public_key("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOHQWcWc3R1F1uI4RF0o8YlMvJgeLqgbIOnsyNzmlmgP me@mac.local"));
        assert!(valid_public_key("ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ"));
        assert!(!valid_public_key("ssh-ed25519 AAAA"), "too short");
        assert!(!valid_public_key("command=\"rm -rf /\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOHQ"), "options");
        assert!(!valid_public_key("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOHQ me\nssh-rsa AAAA"), "two lines");
        assert!(!valid_public_key("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOHQ $(reboot)"), "shell");
        assert!(!valid_public_key("not a key"));
    }

    #[test]
    fn sessions_run_in_the_default_distribution() {
        let list = "  NAME                   STATE           VERSION\n  docker-desktop         Running         2\n  Debian                 Stopped         2\n* Ubuntu-24.04           Running         2\n";
        assert_eq!(pick_distro(list).as_deref(), Some("Ubuntu-24.04"));
        let list = "  NAME              STATE      VERSION\n* docker-desktop    Running    2\n  rancher-desktop   Stopped    2\n  Ubuntu            Stopped    2\n";
        assert_eq!(pick_distro(list).as_deref(), Some("Ubuntu"), "never a container tool's, even as the default");
        assert_eq!(pick_distro("  NAME STATE VERSION\n* podman-machine-default Running 2\n"), None);
        assert_eq!(pick_distro("Windows Subsystem for Linux has no installed distributions.\n"), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn windows_commands_seen_through_mnt_do_not_count() {
        let dir = std::env::temp_dir().join(format!("nook-agents-{}", std::process::id()));
        let (win, own) = (dir.join("mnt"), dir.join("bin"));
        std::fs::create_dir_all(&win).unwrap();
        std::fs::create_dir_all(&own).unwrap();
        for (folder, name) in [(&win, "claude"), (&own, "codex")] {
            let path = folder.join(name);
            std::fs::write(&path, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        }
        // The check's own `/mnt/*` pattern, pointed at this test's stand-in for /mnt (a login shell would reset PATH).
        let script = agent_check().replace("/mnt/*", &format!("{}/*", win.display()));
        let out = std::process::Command::new("/bin/sh")
            .args(["-c", &script])
            .env("PATH", format!("{}:{}:/usr/bin:/bin", win.display(), own.display()))
            .env("SHELL", "/bin/sh")
            .output()
            .unwrap();
        let found = lines(&String::from_utf8_lossy(&out.stdout));
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(found, vec!["codex".to_string()]);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_agent_check_runs_in_a_login_shell() {
        let out = std::process::Command::new("/bin/sh").args(["-c", &agent_script()]).output().unwrap();
        assert!(out.status.success());
    }
}
