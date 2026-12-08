//! Windows Firewall and the companion's port. Nook installs per user, so Windows only asks once whether it may accept
//! connections, and only for the network the computer was on then; on any other network (or after "Cancel") it drops
//! them without a word, and a Mac or phone at home sees a port that never answers. This module checks the inbound rules
//! for Nook's own program and, after one UAC prompt, removes the ones that block it and adds one that allows it.
//!
//! Only Nook's executable is allowed, over TCP. Every connection still has to prove a pairing key before it gets
//! anything (`nook_core::companion::seal`), as on the Mac.

use serde::Serialize;

/// What the firewall does with Nook's program (`companion_firewall_status`).
#[derive(Debug, Clone, Default, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FirewallStatus {
    /// This platform has Windows Firewall.
    pub supported: bool,
    /// A rule allows Nook in and none blocks it; `None` when Windows did not say.
    pub allowed: Option<bool>,
    /// An enabled rule blocks Nook (Windows made it after "Cancel", or on a public network).
    pub blocked: bool,
}

/// The name Nook's own rule has, so it is replaced and not duplicated.
pub const RULE_NAME: &str = "Nook (devices and computers)";

/// Reads `Get-NetFirewallRule` output lines of `Action|Enabled` into a status.
pub fn parse_rules(output: &str) -> FirewallStatus {
    let mut allow = false;
    let mut block = false;
    let mut seen = false;
    for line in output.lines() {
        let mut parts = line.trim().split('|');
        let (Some(action), Some(enabled)) = (parts.next(), parts.next()) else { continue };
        seen = true;
        if !enabled.trim().eq_ignore_ascii_case("true") {
            continue;
        }
        match action.trim().to_ascii_lowercase().as_str() {
            "allow" => allow = true,
            "block" => block = true,
            _ => {}
        }
    }
    FirewallStatus { supported: true, allowed: Some(seen && allow && !block), blocked: block }
}

/// A PowerShell string literal: single quotes, with quotes in it doubled.
fn ps_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "''"))
}

/// The script that reads the rules for `program` (one `Action|Enabled` line each).
pub fn status_script(program: &str) -> String {
    format!(
        "Get-NetFirewallApplicationFilter -Program {} -ErrorAction SilentlyContinue | Get-NetFirewallRule -ErrorAction SilentlyContinue | \
         Where-Object {{ $_.Direction -eq 'Inbound' }} | ForEach-Object {{ \"$($_.Action)|$($_.Enabled)\" }}",
        ps_quote(program)
    )
}

/// The elevated script: drop the inbound rules that block `program`, replace Nook's own rule with one that allows it.
pub fn allow_script(program: &str) -> String {
    let program = ps_quote(program);
    let name = ps_quote(RULE_NAME);
    format!(
        "Get-NetFirewallApplicationFilter -Program {program} -ErrorAction SilentlyContinue | Get-NetFirewallRule -ErrorAction SilentlyContinue | \
         Where-Object {{ $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' }} | Remove-NetFirewallRule; \
         Remove-NetFirewallRule -DisplayName {name} -ErrorAction SilentlyContinue; \
         New-NetFirewallRule -DisplayName {name} -Direction Inbound -Action Allow -Program {program} -Protocol TCP -Profile Any | Out-Null"
    )
}

#[cfg(target_os = "windows")]
mod platform {
    use super::*;
    use base64::Engine as _;
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    fn program() -> Option<String> {
        std::env::current_exe().ok().map(|p| p.to_string_lossy().into_owned())
    }

    /// PowerShell's `-EncodedCommand`: the script as UTF-16LE, in base64, so no quoting can break it.
    fn encoded(script: &str) -> String {
        let bytes: Vec<u8> = script.encode_utf16().flat_map(|u| u.to_le_bytes()).collect();
        base64::engine::general_purpose::STANDARD.encode(bytes)
    }

    fn powershell() -> Command {
        let mut c = Command::new("powershell.exe");
        c.args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null());
        c
    }

    pub fn status() -> FirewallStatus {
        let Some(program) = program() else { return FirewallStatus { supported: true, ..Default::default() } };
        let output = powershell().args(["-EncodedCommand", &encoded(&status_script(&program))]).output();
        match output {
            Ok(out) if out.status.success() => parse_rules(&String::from_utf8_lossy(&out.stdout)),
            _ => FirewallStatus { supported: true, ..Default::default() },
        }
    }

    /// Runs the change as administrator (one UAC prompt) and waits for it; then reads the rules again.
    pub fn allow() -> Result<FirewallStatus, String> {
        let program = program().ok_or("no program path")?;
        let inner = encoded(&allow_script(&program));
        // The outer PowerShell only starts the elevated one; a declined prompt makes Start-Process fail.
        let outer = format!(
            "try {{ $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden \
             -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand','{inner}'; exit $p.ExitCode }} catch {{ exit 1223 }}"
        );
        let out = powershell().args(["-EncodedCommand", &encoded(&outer)]).output().map_err(|e| e.to_string())?;
        match out.status.code() {
            Some(0) => Ok(status()),
            Some(1223) => Err("declined".into()),
            _ => Err(String::from_utf8_lossy(&out.stderr).trim().to_string()),
        }
    }
}

#[cfg(target_os = "windows")]
pub use platform::{allow, status};

#[cfg(not(target_os = "windows"))]
pub fn status() -> FirewallStatus {
    FirewallStatus::default()
}

#[cfg(not(target_os = "windows"))]
pub fn allow() -> Result<FirewallStatus, String> {
    Ok(FirewallStatus::default())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_allow_rule_alone_lets_nook_in() {
        assert_eq!(parse_rules("Allow|True\n").allowed, Some(true));
    }

    #[test]
    fn a_block_rule_wins_over_an_allow_rule() {
        let s = parse_rules("Allow|True\r\nBlock|True\r\n");
        assert_eq!(s.allowed, Some(false));
        assert!(s.blocked);
    }

    #[test]
    fn disabled_rules_and_no_rules_do_not_allow() {
        assert_eq!(parse_rules("Allow|False\n").allowed, Some(false));
        assert_eq!(parse_rules("").allowed, Some(false));
        assert!(!parse_rules("Block|False").blocked);
    }

    #[test]
    fn paths_with_quotes_stay_one_literal() {
        let script = allow_script(r"C:\Users\o'neil\AppData\Local\Nook\Nook.exe");
        assert!(script.contains(r"'C:\Users\o''neil\AppData\Local\Nook\Nook.exe'"));
        assert!(script.contains("-Action Allow"));
        assert!(status_script("C:\\Nook.exe").contains("Inbound"));
    }
}
