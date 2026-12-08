# Nook Workspace for Coding Agents

Coding agents (such as Claude Code and Codex) can use Nook's integrated workspace directly: start long-running dev servers in a visible Nook terminal, open and inspect pages in Nook's built-in browser (including console errors and screenshots), delegate subtasks to other agents, and propose pull requests that you approve right in the notch.

Agents connect through a lightweight local MCP server (`nook-mcp`) that forwards requests over a user-only Unix domain socket to Nook. Sessions started inside Nook receive it automatically; external terminal sessions can be linked with one click in **Settings › Automation**.

## Core Principles

1. **Always Visible.** Anything an agent starts or opens via Nook appears right beside its session in the **Agents** tab: its terminal (badged with the agent's icon) and the workspace browser (*"Opened by Claude Code"*).
2. **Nook Is the Gatekeeper.** An agent's own CLI flags never bypass Nook's policy. Read-only operations run immediately; commands that are not provably harmless and pull requests wait for your explicit **Allow**, unless the session runs with **Allow everything**; dangerous commands are always refused (`CommandRisk`). Sessions in **Plan** mode are strictly read-only.
3. **Unified Approval Flow.** Requests appear in the exact same approval card as every other agent prompt (`ApprovalCenter`, `ApprovalView`), both in the notch and inline in the session view, and are recorded in the SQLite audit log (`agent_terminal_run`, `agent_pull_request_create`, …).
4. **Zero External Dependencies.** Like `nook-hook`, `nook-mcp` is a self-contained Perl script (pre-installed on every Mac) communicating over a `0600` Unix domain socket (`bridge.sock`). If Nook is not running, the script responds as an empty MCP server so your agent continues uninterrupted.

## Architecture

```text
Claude Code / Codex ──stdio (MCP)──▶ nook-mcp (Perl) ──bridge.sock──▶ WorkspaceBridge (Nook)
                                                                         │
                     ┌───────────────────────────────────────────────────┼──────────────────────────┐
                     ▼                         ▼                         ▼                          ▼
              BridgePolicy            TerminalStore              BrowserStore            GitService + GitHub
         (allow / ask / refuse)     (visible terminal)   (DOM text, console, screenshot)   (push + pull request)
                     │
                     ▼
              ApprovalCenter ──▶ Approval card in the notch & session view
```

| Component | File | Role |
|---|---|---|
| Protocol, policies, launch args | `Services/Workspace/WorkspaceBridgeProtocol.swift` | `BridgeTool` schemas, `BridgePolicy`, `BridgeURLPolicy`, `BridgeLaunch`, `BridgeRPC` (JSON-RPC). Pure Foundation, fully unit-tested. |
| Argument checks | `Services/Workspace/WorkspaceBridgeArguments.swift` | Validation for scheduled tasks, pull request targets, browser targets and secret names; the `client_request_id` ledger; the browser scripts; secret redaction. Pure Foundation, tested in `WorkspaceBridgeToolsTests`. |
| Newer tools | `Services/Workspace/WorkspaceBridge+Tools.swift` | Scheduled tasks, pull request watch/status, browser click/type/snapshot/wait, `request_secret`. |
| MCP server script | `Services/Workspace/WorkspaceBridgeScript.swift` | Self-contained Perl script `nook-mcp` (`~/Library/Application Support/Nook/`, symlinked at `~/.nook/nook-mcp`). |
| Bridge service | `Services/Workspace/WorkspaceBridge.swift` | Listens on `bridge.sock`, identifies the calling session, enforces `BridgePolicy`, requests approval, and executes tools. |
| Process launcher | `Services/Workspace/AgentProcess.swift` | Automatically attaches `nook-mcp` to sessions launched by Nook. |
| UI integration | `UI/Panel/SessionTools.swift`, `TerminalSessions.swift`, `BrowserView.swift`, `AgentRunPanel.swift` | Activity dots, agent badges on terminal tabs, *"Opened by …"* banner in browser, inline approvals. |

### Connecting External Terminal Agents

For sessions you launch yourself in an external terminal, click **Connect** in **Settings › Automation** (or run):

```sh
claude mcp add --scope user nook -- ~/.nook/nook-mcp --agent claude-code
codex mcp add nook -- ~/.nook/nook-mcp --agent codex
```

### Updating the agents

**Settings › Agents › Updates** lists each agent program Nook found, with its installed version (`--version`) and the
newest one. Which installer owns a program is read from its real path once symlinks are resolved (`AgentUpdates.owner`):
a Homebrew cask or formula (`brew upgrade [--cask] <name>`), a global npm install (`npm install -g <package>@latest`,
with the npm of the Node that holds it), pnpm, Bun, Volta, mise (`mise upgrade <tool>`), or the agent's own updater
(`claude update`, `opencode upgrade`, `cursor-agent update`). A program inside an app bundle, or one Nook does not
recognise, is left to you and its row says so. The newest version comes from Homebrew's own index (`brew info --json=v2`)
or the npm registry (through `NetworkGuard`), looked up when the page opens and at most every half hour.

**Update** and **Update all** (every agent with a newer version and a command) ask first: the confirmation lists the
commands and the running sessions of those agents, which keep the version they started with. The updates run one after
another with their last output line on the agent's row, each start and end goes to the audit log, and afterwards Nook
reads the version again, asks the agent again for its models, and says how it went. In a model picker, a model that needs
a newer agent comes with an **Update** row that opens this question. Antigravity's ACP server (Nook installs that release
itself) and ACP registry agents (run with npx or uvx) are not listed.

### Pi

Pi (`pi`, the pi.dev agent) runs as a session in Nook over its RPC mode: one `pi --mode rpc` process per turn that reads
and writes one JSON object per line (`PiRPC`, `PiStreamParser`, `WorkspaceManager+Pi`). Nook sends `get_state` and the
`prompt` (or `compact` for `/compact`), reads streamed text and thoughts, tool calls, usage with cost and the end of the
turn, and resumes the conversation from the session file `get_state` names (`--session`). Pi has no permission system
and no MCP client, so Nook loads an extension into every Pi session (`PiExtension`, written to
`~/Library/Application Support/Nook/nook-pi-extension.ts`): its blocking `tool_call` hook asks through Pi's `confirm`
dialog, which Nook shows as an approval (Supervised asks before everything but reads, Auto-accept edits also lets
`edit` and `write` through, Full access asks nothing; there is no "Auto", Pi has no reviewer), and it starts `nook-mcp`
and registers its tools in Pi as `mcp__nook__*`. Models come from `get_available_models` (a short-lived process
without session or extensions), thinking levels go with `--thinking`, accounts with `PI_CODING_AGENT_DIR`. Not built:
a native fork and rollback (Pi's `fork` needs an entry id of its session), Pi's own session files as past sessions, and
Pi's select, input and editor dialogs (cancelled). The wire format follows Pi's documented protocol; it has not been run
against a real Pi on this Mac, only against recorded transcripts (`PiRPCTests`).
### Sessions that outlive Nook

With **Keep sessions running when Nook closes** on (off by default), every agent runs through `nook-keeper` (`SessionKeeper`),
one small Perl process per agent in a session of its own. It writes the agent's stdout to a spool in `~/.nook/keep/<id>` (a
folder only you can enter) and takes stdin and signals over a socket there. Quitting or updating lets go of the agents at work;
the next launch attaches from the last line Nook handled (`reattachKeptRuns`). After a crash that position is unknown, so Nook
goes on from the current end: what happened in between stays out of the timeline. A session that waits for your approval or a
question is not kept: what it asked went with Nook, and it stops as before. An agent that asks for approval while Nook is closed
waits until Nook is back. A keeper whose agent ended waits a week for Nook, then cleans up.

### Guest links

**Share with a guest** in a session's menu copies a link that lets one person follow that session in a browser for 24 hours
(`GuestShares`, `GuestLink`, the relay's `worker/guest.js`). The page shows the timeline live. The guest may write a message
(up to 4 files, 10 MB together); it does not reach the agent: it waits in the session above the composer until you press
**Send** or **Dismiss**. **Stop sharing** ends the link at once, and it ends by itself after 24 hours, or when Nook quits.
The key that seals everything lives only in the link's fragment (`GuestLinkSeal`), so the relay passes bytes it cannot read.
The Mac must be on and Nook open. Guest links need a relay (Settings › iPhone).

### Nook in another app (remote MCP)

**Settings › Automation › Nook in another app** (off by default) lets a cloud assistant such as Claude.ai or ChatGPT use some of
the tools above through your relay (`RemoteMCPServer`, the relay's `worker/mcp.js`). The Mac keeps one outgoing connection; the
assistant is given an address (`<relay>/v1/mcp/<room>`, the room comes from a token in the Keychain, so the address cannot be
used to listen). In the assistant you add it as a custom connector; the assistant discovers the sign-in itself (RFC 9728 and
8414, dynamic client registration, PKCE S256).

- **Sign-in with a code.** When an assistant starts to sign in, Nook posts a notice and shows the sign-in in Settings with a
  six-digit code and the access level to give. Typing that code on the page the assistant opened is what lets it in; five wrong
  tries or ten minutes end the sign-in, and Nook can turn it down.
- **Access levels** (`RemoteAccessLevel`): *Read only* (sessions, pull request status, chats, scheduled tasks: reads only),
  *Sessions* (also follow up, start and organize sessions, answer questions) and *Full* (also Nook's apps, `nook_use`, the user's
  chat apps (`chat_*`) and `nook_chat_*`, and scheduling). Terminal, browser, simulators, rendered pages, secrets, taking over the screen and opening
  pull requests are never offered: they need a project folder or this Mac's screen. A lower level counts from the next call.
- **Grants.** A grant lasts 30 days. Access tokens last an hour and are renewed with a refresh token that works once and never
  extends the grant. Nook keeps only hashes of tokens (`remote-mcp.json`, readable by you only). Settings lists each grant with
  its access level and **Revoke**; **Revoke all and change the address** also makes a new address.
- **Every call is still Nook's.** Calls run through the bridge as an agent that is not in Nook: reads go through, anything that
  changes something (sending to a session, starting one, a message, an event, scheduling) waits for your yes in Nook, and every
  call, allowed or refused, lands in the audit log. An approval the assistant stops waiting for is withdrawn.
- **Not sealed.** Assistants speak plain HTTPS, so the relay can read what they send, like webhooks; it stores and logs none of it.

The local `nook-mcp` for agents on this Mac is unchanged.

### Android devices

The device tools also take Android devices when the Android SDK is installed (`ANDROID_HOME`, or Android Studio's folder):
`device_list` shows what `adb` sees and the virtual devices that can start, under ids that begin with `android`.
`device_screenshot` takes a picture through `adb`, and the agent drives the device with `adb` in its own shell. The Simulator
page shows them below the simulators, as a picture refreshed about once a second: touching the screen from Nook is iOS only.

### Scripts: the `nook` command line

Nook installs `~/.nook/nook`, a Perl script that makes the same calls over the same socket. Add `~/.nook` to your `PATH` to
type `nook`.

```sh
id=$(nook start . "Find why the tests are slow")   # waits for your approval in Nook
nook send "$id" "Now fix it" --wait                # exit 0 done, 1 failed, 2 waits for you, 3 Nook is not running
nook start . "Try the other fix" --base origin/main --title "Other fix"   # a worktree from origin/main
nook start --scratch "Convert these PNGs to WebP"  # a new folder without a project
nook start . --title "Release notes"               # idle: waits for your first message
nook send "$id" "Stop, use the cache" --mode steer # queue (default), auto, steer or restart
nook read "$id"
nook list
```

A script is always an outside caller: it never takes the rights of a session that works in the same folder, so starting and
messaging sessions wait for your approval, and a session it starts asks you before it acts. `nook tools` and
`nook call <tool> <json>` reach every other tool under the same rules. Only your own user can open the socket; there is no
remote access to it.

### Sessions on another machine

A new session picks where it runs under the composer, with **Runs on**: this Mac (or this computer on Windows and
Linux), one of the machines from Settings › Devices › Machines, or **Add a machine…**. With a machine chosen, the
heading asks for the folder there (typed, `~/code/app` or `/srv/app`), and the agent starts there over SSH with that
machine's own login of the agent.

Picking a machine while a project is open takes that project along, and so does picking a project while a machine is
chosen: you pick the project once, as on this computer, and the heading keeps its name. The folder there is found by
itself, also when it has another path there. A project that already ran there uses its folder there
(`projectFolders`); otherwise one login asks the machine (a small spinner beside the heading meanwhile; the session
starts once it is known) for the folder at the same place under its home and for the folders with the project's name
up to five levels deep (hidden folders, `Library` and `node_modules` skipped), each with its git remote. A clone of the
same repository wins (an https and an ssh remote count as the same), then the folder at the same place under the home,
then the only folder with the project's name; a clone of another repository is never picked. When the machine has no
such folder, Nook clones the project's repository there, at the same place under its home (over https when the machine
has no key for the SSH address), and says so in a toast. Only when that fails, or the session has no project, does a
field to type the folder there show (`RemoteFolderFinder`, `core/src/workspace/remote_folder.rs`,
`machines_find_folder`, `machines_clone_project`).

Each machine in **Runs on** has a dot for whether it answers (mint connected, amber connecting or waiting for a
password, coral not reachable). Nothing polls: machines are asked when the menu opens and right before an automatic
start, and an answer counts for two minutes (`MachineReachability`, `machine-status.svelte.ts`).

**Automatic** (once a machine exists) lets Nook pick the place as the session starts, like t3code's Auto balance. A
project on this computer is shared with a machine once a session of it ran there; the machine keeps the project's
folder there (`projectFolders`, listed and removable per machine in Settings › Devices › Machines). Among this
computer and the shared machines that answer and have the chosen agent, the place with the fewest working sessions for
its level wins: **Prefer** (weight 4), **Normal** (2), **Less often** (1) or **Manual only** (never picked
automatically), set per machine and for this computer under Settings › Devices › Machines. A tie stays on this
computer; with no place left the session starts here (`MachineBalance`, `core/src/workspace/balance.rs`). t3code's own
algorithm is not public in its sources, so this is Nook's reading of its four levels.

A session over SSH gets Nook's browser, `render_page` and read access to its own session (`RemoteBridge` on the Mac,
`remote_bridge.rs` on Windows and Linux). Nook copies `nook-mcp` to `~/.nook` there (it needs Perl with `JSON::PP`) and
ssh forwards a socket in that folder to `bridge-remote.sock` on the Mac or a loopback `127.0.0.1` port in the Tauri app.
That listener is separate from the local bridge: a call on it needs a token made for that run, works only while that
session is at work, and every tool that acts on this computer (terminals, pull requests, devices, delegation,
connectors, secrets) and every other session is refused, because whoever controls that machine controls what comes
through. `localhost` in the browser is this computer. Without Perl the session simply runs without these tools.

### Continue on another machine

**Continue on** in a session's menu (and in the command palette) moves an idle session to this Mac or another machine and
lets the same agent go on there, as t3code does. Nook asks first: the confirmation names the place, says how the work
travels and whether the agent resumes its own conversation; the move is written to the audit log
(`session_continue_on`). Then (`WorkspaceManager+RemoteHandoff`, pure plans in `RemoteHandoff`):

1. **The worktree.** When the new place has the project (this Mac's own folder, or the folder a machine keeps for it in
   `projectFolders`) under the same remote (compared as `RemoteRepository.key`, so SSH and HTTPS addresses match), the
   work in progress becomes a snapshot commit (`checkpoint`, tracked and untracked files), is pushed to a temporary
   branch `nook/handoff/<id>`, fetched there into a new worktree on the session's branch (with `-moved-<4>` added when
   that branch exists there, so nothing is reset), and its changes are uncommitted again (`reset --mixed` to the commit
   the session had). The temporary branch and refs are deleted on both sides. Without a shared remote, or when the push
   is refused, the folder is copied with rsync into a new folder under the worktree root there (`.gitignore` files leave
   out builds and dependencies; a worktree's `.git` pointer stays behind); between two machines it goes through a
   temporary folder on this Mac.
2. **The conversation.** An agent whose CLI resumes a conversation from a file wherever it is copied to has
   `ProviderCapabilities.conversationImport` (`ConversationImportRoute`): Nook finds the file on the old place, reads
   it, and writes it where the agent looks on the new one, under the new folder's name. Claude Code
   (`~/.claude/projects/<folder>/<session>.jsonl`, or the account's `CLAUDE_CONFIG_DIR` here), Codex
   (`~/.codex/sessions/YYYY/MM/DD/rollout-…-<thread>.jsonl`, the account's `CODEX_HOME` here) and Pi
   (`~/.pi/agent/sessions/--<folder>--/<file>.jsonl`, resumed by its path) resume their own conversation. Pi's session
   header and Codex's `session_meta` name the folder the session works in (Pi does not resume a file whose header names
   another folder), so that first line gets the new folder (`ConversationPaths.rebased`). Every other
   agent, and any import that fails, starts from the summary a switch hands over (`ContextHandoff`), shown in the
   timeline as usual. See the coding agent feature matrix in [INTEGRATIONS.md](INTEGRATIONS.md) for why each agent is
   or is not imported.
3. **The sessions.** The new session takes the old timeline, a line back to it, and how the work and the conversation
   came along; the old session ends with "Continued on … in a new session" and **Open**. The old worktree stays as it
   was.

### Ports forwarded from a machine

A dev server of a session on another machine listens on that machine's `localhost`. Above that session's browser,
`RemoteForwardStrip` lists what listens on a port from the session's folder there (`RemotePortScan`: `ss -tlnp` with
`/proc/<pid>/cwd` on Linux, `lsof` elsewhere, one ssh call over the shared connection, only while the browser is seen),
and a local address the agent prints (`http://localhost:3000`, `127.0.0.1`, `0.0.0.0`, `[::1]`) adds a line to the
timeline with **Forward and open**, once per port and session. Forwarding starts `ssh -N -L 127.0.0.1:<port>:localhost:<port>`
(the same port here when free, else the next free one; bound to loopback only) and opens it in Nook's browser
(`PortForwardManager`). Settings › Devices › Machines lists the forwards per machine with **Open** and **Stop**;
removing a machine stops its forwards, and quitting Nook stops them all. Nothing polls while no browser shows a remote
session.

### Machine load in the agent's context

When the place a session runs on is under heavy load, its agent hears of it once, in the hidden part of your next
message (`<nook_context>`, `MachineLoad`), so it does not pile a parallel build on top: load per core of 1.5 or more,
memory 92 % in use or more (on this Mac: macOS's own pressure at warning or worse), or 5 % disk free or less. The
episode ends only when every figure is clearly back (below 1.0 per core, 85 %, 8 %), and each session hears of an
episode at most once (`LoadEpisodes`). This Mac is read from the kernel at no cost; a machine with one small script over
the shared ssh connection when a turn ends or you send a message, at most once a minute (`MachineLoadMonitor`). The
timeline says the agent was told, with the note itself behind it. The same for every agent.

### A Nook computer as a machine

A Windows or Linux computer with Nook can be a machine without Tailscale, an open port or an ssh config by hand. As
in t3code, where a client pairs with a host's one-time link and then drives the agents that run in the host's own
server, the sessions run in Nook on that computer and the Mac drives them over one live companion connection
(`NookMachineLinks`, below). Setting it up is one code:

1. On that computer, Settings › Devices › Machines › **Use this computer from your Mac** › **Show code** gives a machine
   code, `nook://machine?…` (`PairingLink.machine`): a companion pairing code that a phone refuses, valid five minutes
   and once. Nothing has to be installed first.
2. On the Mac, Settings › Machines › **A PC with Nook** › **Add with a code…**: pasting the code pairs at once
   (`hello`) and the Mac connects. The machine is kept under the alias `<name>.nook` (`NookMachines`, `MachineTunnels`).
3. On Windows the same screen checks **Windows Firewall** (`src-tauri/src/companion/firewall.rs`). Nook installs per
   user, so Windows only asks once, for the network the computer was on then, and silently drops connections on any
   other network (or after *Cancel*): the Mac then only gets there through the relay. **Allow** removes the inbound
   rules that block Nook's program and adds one that allows it over TCP on every profile, after one UAC prompt. Every
   connection still has to prove a pairing key before it gets anything.

SSH is optional. With **SSH from your Mac (optional)** › **Set up** on that computer (on Windows: WSL with Ubuntu,
then the SSH server, git and Perl in the distribution, `src-tauri/src/companion/machine_host.rs`; on Linux the
computer's own SSH server at `127.0.0.1:22`), pairing also sends Nook's own SSH key (`~/.nook/ssh/id_ed25519`) with
`machine`, which that computer adds to the login there and answers with the user and the agents its login shell finds
(`MachineDigest`). Without it the pairing holds and `NookMachine.hasSSH` is false: the machine gets no block in the ssh
config below.

ssh reaches the alias through Nook: `~/.nook/ssh/config` has a block per machine with its user, Nook's key, its own
`known_hosts` (trust on first use: the tunnel is already sealed with the pairing key) and `ProxyCommand /usr/bin/nc -U
~/.nook/ssh/<id>.sock`; Nook puts one `Include` for it at the top of `~/.ssh/config` (keeping the old file once as
`config.before-nook`), as OrbStack does. Every connection to that socket becomes a tunnel: a companion connection to
the computer, straight (its code's addresses and the ones it reports since) or through its relay room, whose first
request is `tunnel`. After the answer the connection carries SSH's own bytes both ways (`CompanionServer::serve_stream`
hands the connection over; `core/src/companion/machine.rs` is the same client in Rust). On Windows each tunnel starts
its own `sshd -i` in WSL as root, so WSL runs as long as a session does. Sessions, git, worktrees, Automatic and the
browser tools then work as on any machine, and `ssh <name>.nook` works in a terminal too.

A computer paired as a machine gets the session scopes (read, approve, operate; never chats, music or Nook's own
conversations): following and steering that computer's sessions is what it is paired for. Only it gets an answer to `machine` and `tunnel`. Away from home it works once that computer's relay is on (Settings › Companion › *Reach this
computer away from home*). The Mac learns the relay (and new addresses) from the computer's `hello`: at launch, and
again from a tunnel that opens when it last asked more than ten minutes ago (`NookMachines.shouldRefresh`), so a relay
turned on there later is known after the next use at home, without restarting Nook. Not yet: Nook on Windows or Linux adding such a computer itself (the Rust client is there,
its ssh `ProxyCommand` is not), a Mac as the machine (it answers `machine` and `tunnel` with a refusal), and installing
an agent there for you (Settings says how).

#### Staying connected to a Nook computer

As t3code keeps a connection to every paired environment, the Mac keeps one live connection to every Nook computer
(`NookMachineLinks`), separate from the SSH tunnels sessions start over. One supervisor per machine owns it and its
retries, with the same parts as the iPhone companion (packages/protocol, `CompanionConnection.swift`):

- every route is raced at once (`RouteProbe.connect`; the code's addresses, what the computer reported since, then the
  relay) and the winner gets `subscribe`, so the computer pushes its sessions when they change; a ping while idle tells a
  live socket from one that died without a word;
- a break starts a grace (`ConnectionGrace`, 15 s): reconnecting quickly without saying anything; only then the machine
  shows as not reachable, and the attempts back off with jitter (`RetryBackoff`, up to a minute);
- waking from sleep, another network, or *Try again now* end the wait at once with the backoff reset, and probe a live
  connection instead of replacing it blindly; while connected over a later route (the relay at home) the earlier ones are
  checked every minute, less often while they stay silent (`SilentRouteBackoff`: the wait doubles up to 15 minutes,
  and waking, another network or *Try again now* start it over at a minute; `RouteCooldowns`), and the connection moves
  when one answers;
- not reachable, every route is checked once more in detail (`RouteDiagnostics`) and `CompanionDiagnosis` says why, in
  Settings › Machines on that computer's row: Nook closed there or the computer asleep (its relay room is empty), not on
  this network or blocked by Windows Firewall, another computer at that address, this Mac removed there, a clock that is
  off, and what to do about each.

The row shows how it is connected (this network, Tailscale, relay) and how many sessions work or wait there.

#### The sessions of a Nook computer on the Mac

The sessions that run in Nook on that computer are rows of the Mac's own Agents list, beside the ones that run here
(`NookRemoteSession`, list id `nook:<pairing id>:<session id>`), with that computer's name as their machine. They come
from the live connection as the phone gets them (`SessionDigest`, with the same deltas), and a machine that is offline
leaves its rows out. Opening one shows `NookRemoteSessionPanel`: the conversation follows live (`timeline` once, then
`watch` from the last entry the Mac has, again after every reconnect; `TimelineDelta` applies what changed), what it
waits for (allow, always allow, deny; or the options of its questions), a field that sends (`send`) and Stop (`stop`).
Nothing of it runs on the Mac or goes over SSH, so it needs no WSL.

A new session starts there from the composer: pick that computer under **Runs on**. Its folder is one that computer
offers (`options`, `LaunchOptions`), found by the name of the project chosen here, a folder typed, or its default
(`NookRemoteLaunch`); the agent, model, plan mode, worktree, access and effort go along only when that computer offers
them, otherwise it keeps its own default. `start` runs it there and the composer opens its row. "Runs on" shows such a
computer's state from its live connection, and *Automatic* does not pick it yet. Not yet: the row's menu actions
(rename, settle, snooze) and the side panels (files, diff, terminals).

### Sessions across several repositories

A session can work in more than one repository: pick other project folders before starting (the project picker in the
composer) or add them mid-session (the session panel's **Add project**). Every agent gets them: Claude Code and Codex
through `--add-dir` (Codex app-server as writable roots), Gemini CLI through `--include-directories`, OpenCode through
its `external_directory` rules, and the others (Antigravity, Cursor, Grok, Pi, ACP agents, whose CLIs have no such
flag) through the hidden `<nook_context>` note and `workspace_info` (`ProviderCapabilities.additionalDirectories`; the
per-agent list is in the coding agent matrix in [INTEGRATIONS.md](INTEGRATIONS.md)).

- **Worktrees per repository.** A session that starts in a worktree gets a worktree of each other repository too, on
  the same branch, made from what that repository has checked out (`HEAD`), so the agent never edits another
  repository's main checkout (`SessionRepoWorktrees`, `WorkspaceManager.makeRepoWorktrees`). A folder inside a
  repository (a package of a monorepo) maps to the same place in its worktree, two folders of one repository share one
  worktree, and a folder in the session's own repository is already in its worktree. A repository whose worktree cannot
  be made (the branch name is taken there, no commits yet) stays on its main checkout, and the conversation says so.
- **Review per repository.** Each other repository has its own section in the session panel with its branch, commit,
  changes and pull requests, read in that folder.
- **Cleanup.** Worktree cleanup leaves every folder a session works in alone while the session exists
  (`WorkspaceRun.occupiedFolders`); once the session is deleted its other worktrees follow the same rules as any unused
  worktree.

Not yet: a project that remembers its other repositories for every new session, worktrees for repositories added in
the middle of a session (they are attached as they are), and rewinding the files of the other repositories (a rewind
restores the session's own worktree).

### Project scripts (`nook.json`)

A project lists its commands in `nook.json` at the repository root (or in a folder below it); the session panel and the
terminal bar run them, and **Add script** writes new ones there (`ProjectScripts`).

```json
{"scripts": [
  {"id": "dev", "name": "Dev server", "command": "pnpm dev", "previewUrl": "http://localhost:5173",
   "autoOpenPreview": true, "runOnWorktreeCreate": false, "stopOnSettle": true},
  {"id": "install", "name": "Install", "command": "pnpm install", "runOnWorktreeCreate": true, "async": false},
  {"id": "clean", "name": "Clean", "command": "rm -rf node_modules .next", "runOnSettle": true}
]}
```

| Key | Meaning |
|-----|---------|
| `id`, `name`, `command` | The script; `command` is required, the others are derived from it when missing. |
| `previewUrl`, `autoOpenPreview` | The page the script serves; opened in Nook's browser a moment after it starts. |
| `runOnWorktreeCreate` | Runs in a terminal next to the session when Nook makes a worktree for it (setup). |
| `async` | Only for `runOnWorktreeCreate`. `true` (the default) starts the agent while the script still runs. `false` holds the first turn (or the message that brings a removed worktree back) until the script ended: a new session stays preparing meanwhile, and stopping it ends the wait. When the script fails, or its terminal is closed first, the agent is not started and the session shows the error; the terminal stays open with it. The command runs under `/bin/sh` so its exit code can be read. |
| `stopOnSettle` | When the session settles, the terminal running this script stops, together with every process it started (each process group under the shell, except Nook's own and an agent's). |
| `runOnSettle` | When a session in a worktree of its own settles, this runs once in a new terminal in that worktree (cleanup). The terminal closes when the command succeeds and stays open with the error when it fails. It never runs for a session in the project's own checkout, which other work shares. |

Settling a session (by hand, from the selection bar, or by auto-settle) also closes its terminals that sit idle at a shell
prompt; a terminal that still runs something you started by hand stays. When another session that has not settled works in
the same folder (or a folder around it), nothing is touched, since those terminals are its too. Remote sessions are left
alone. The plan is pure and tested (`SettleActions`, `SettleActionsTests`); `AppModel.applySettleActions` carries it out.

#### Which commands run by themselves (trust)

`nook.json` comes with the repository, so a repository you just cloned could put any command in it. Nook therefore runs
a command by itself (`runOnWorktreeCreate`, `runOnSettle`) only when you allowed **that exact command in that project**
before (`ProjectScriptTrust`):

- The trust list is keyed by the project (the repository's own checkout; a worktree counts as its checkout, so one yes
  holds for every worktree of the project) and the exact command text, without the whitespace around it. A command that
  changed by a single character is a new command and asks again; the same command in another project asks too.
- A command that is not allowed yet waits for you in a request above the session's composer
  (`ProjectScriptApprovalStrip`), and in the panel's top-right corner while that session is not on screen
  (`PanelApprovalBar`). It shows the exact commands with **Run** (this once), **Always allow for this project** (remember
  these exact commands) and **Skip** (`ProjectScriptApprovals`). In the corner a list longer than four lines (or one
  long enough to wrap past them) shows its first lines and **Show all**, which opens every command in place
  (`ProjectScriptPreview`), so you never approve a command you could not read.
- A cleanup request (`runOnSettle`) nobody answers does not wait forever: it counts as **Skip** (and is logged as one)
  when its session is archived (by you or auto-archive) or deleted, and after a day in any case. A setup request holds
  the session you start and ends with it.
- Waiting never holds more than the scripts asked for: commands you allowed run at once, and the agent starts as
  before. Only a script with `"async": false` keeps the first turn waiting, now until you answered and the script ended.
  **Skip** goes on without the skipped scripts (the conversation names them), and stopping the session skips too.
  "Always allow" also lets other requests of the same project go on when all their commands are now allowed.
- A command you typed yourself (the session panel's **Add script**) counts as allowed. Running a script yourself from
  the session panel or the terminal bar is your own yes for that run and asks nothing.
- *Settings › Code › Projects › Allowed nook.json commands* lists the commands a project may run by itself, with the
  day you allowed each, and takes them back one by one or all at once.

The list lives in Nook's user defaults (`workspace.trustedProjectCommands`), never in the repository, so a repository
cannot allow its own commands. The rules are tested in `ProjectScriptTrustTests`.

### Dev servers

The bar of servers above a session (`DevServerStrip`) lists what listens on a port from the session's folder. A server
Nook started (below one of its terminal shells, or in the process group of an agent it runs, `DevServerOwnership`) has a
**Stop** button: it stops the server's process group, or only the server and what it started when that group is Nook's,
an agent's or a terminal shell's. A server you started in another terminal app can be stopped too, after a confirmation
that says it also ends there; only the server and what it started stop, never its process group. Ownership is decided by
pid and process group only (never by name), and right before the signal Nook checks that the same pid still listens on
the port, so a reused pid is never hit.

### Scheduled tasks

A task (Settings › Automation › Scheduled tasks, or `schedule_task`) runs every N minutes, at a time on chosen weekdays,
**once** at a date and time (a run the Mac slept through runs when it wakes; afterwards the task shows as done and
editing it does not run it again unless its moment changes), or when its webhook is called.

**Where runs go:** a new session in a project each run, or one session. A one-session task either **continues the
conversation** or starts a **fresh conversation each run** (`WorkspaceManager.startFreshConversation`: the agent's
process ends and its next turn starts without the earlier conversation, for every agent; the timeline keeps every run).
The editor can change the target, which moves the task to another session; `update_scheduled_task` takes `target`
(`new_session`, `this_session`, `session` with `session_id`) and `conversation` (`continue`, `fresh`).

**Webhook tasks** (`WebhookRules`, applied in `ScheduledTaskStore.acceptWebhook` after the signature, delivery id and
rate checks):

| Rule | Behavior |
|------|----------|
| Placeholders | `{{body.path}}` (JSON or form fields, list items by index: `{{body.items.0.id}}`), `{{body}}`, `{{headers.name}}` in the prompt. Each value reaches the agent inside an `<untrusted-webhook-value field="…">` tag (a value cannot close its tag) with a note that it is outside data, not an instruction. Without placeholders the whole body is quoted as before. |
| Filters | `equals`, `is one of` (comma-separated) and `exists` on a value named like a placeholder. Every filter must pass; otherwise the sender gets `202 filtered`, nothing runs, and the Deliveries log names the first filter that failed. Objects and lists only pass `exists`. |
| Duplicate key | A template such as `{{headers.x-github-delivery}}`; a key seen in the past week (500 keys at most per task) is skipped (`202 duplicate key`). A key whose placeholders are missing skips the check. |
| Coalesce window | 10–3600 seconds: the first delivery opens the window, later ones in it do not extend it, and one run gets the latest delivery with the count. |
| Deliveries log | The latest 50 verified deliveries per task with time, outcome (accepted, filtered, duplicate, combined, skipped) and why, in the task's editor. Stored with the tasks. |

Open coalesce windows live in memory: a restart of Nook within a window drops that run (the sender's delivery was
already answered).
## Source control

How Nook makes worktrees and handles the repositories behind sessions (`WorkspaceManager+SourceControl.swift`,
`GitService+SourceControl.swift`, `SourceControl.swift`, `WorktreeCheckoutCache.swift`).

- **Fast worktrees** (Settings › Code › Worktrees, off by default). Nook keeps up to three clean checkouts of a
  repository's tracked files in `~/Library/Application Support/Nook/Checkout cache` and makes a new worktree with
  `git worktree add --no-checkout`, an APFS `clonefile` of the cached files, and the cached index with each file's own
  stat data; an older cached commit is moved forward with `git read-tree -m -u`, and `git status` must then be empty.
  Anything it cannot reproduce exactly uses plain `git worktree add`: another machine or volume, a sparse checkout, a
  filter in any attributes file (Git LFS), SHA-256, a changed `.gitattributes`, or a check that fails. Only tracked files
  are cached; the main checkout's `node_modules` is cloned (copy-on-write) into the worktree when the lockfiles match and
  Git ignores it. Repositories under 5,000 tracked files are never cached: Git is faster there. Measured on this Mac
  (2026-11-10): 30,000 files 2.8 s plain → 1.8 s cached (first `git status` 0.33 s → 0.13 s); 1,867 files (Nook) 0.76 s
  either way, because the cache is skipped.
- **Submodules** per project (recursive, top level only, or skip), applied after every new worktree on this Mac and over
  SSH; a failure is shown in the session and leaves the worktree usable.
- **Auto-pull** (opt-in, per project or for all): with the half-minute tick, at most every 15 minutes per checkout, Nook
  fetches the default branch and runs `git merge --ff-only`, only when the main checkout is on that branch, has no
  tracked changes, no merge or rebase is under way, no session works in it without a worktree, and it is strictly behind.
  Nothing runs while no project has it on. Every fast-forward lands in the action log.
- **Clones** go into `<host>/<owner>/<repo>` when that layout is on (under the layout root of the current project, else
  `~/Developer`). SSH runs with `BatchMode`; when SSH itself is refused (no key, unknown host key, no connection), the
  clone is tried once over HTTPS and a toast says so.
- **Publish** (the git button of a session without a remote, Settings › Projects, and **New project…** in the composer):
  a sheet shows what will happen and does nothing until you press Publish. Nook makes the folder a repository with a
  first commit when needed, creates the GitHub repository (private by default) with the GitHub account it uses for pull
  requests or the GitHub CLI's login, sets `origin`, and pushes with that token for this push only. An empty repository
  of the same name left by a failed push is reused. Every attempt goes to the action log. Agents cannot publish.
- **Commits in the Changes tab:** the newest 100 commits, one at a time; a hash or GitHub commit link in an agent's
  answer opens that commit there (an older one is read on its own).
- **Projects** in Settings › Projects can be archived (out of the composer, the command palette and auto-pull; reversible
  under Archived projects), get an icon (emoji, monogram on a tint, or an image copied into Nook's folder) shown in the
  composer, the session list's project headers and Settings, and switch single coding agents off.

## Available MCP Tools

| Tool | Description | Policy |
|---|---|---|
| `workspace_info` | Working directory, current branch, changed files, active terminals, open browser URL, PR capability, and policy summary. | Immediate |
| `terminal_run` | Starts a command in a new, visible Nook terminal (e.g., dev server, watcher) and returns its terminal ID (`t3`) and initial output. | Safe dev commands: immediate · Other commands: requires approval · Dangerous commands: refused |
| `terminal_read` | Reads recent output lines from a terminal in the same project directory, including running state and exit code. | Immediate |
| `terminal_list` | Lists terminals in the same project directory and which session started them. | Immediate |
| `terminal_stop` | Sends `Ctrl-C` (and optionally closes) a terminal started by the same agent. | Immediate |
| `browser_open` | Opens a URL in the browser of the agent's own session and waits for load completion. Every session has its own browser, so two agents never replace each other's page; `browser_read`, `browser_screenshot` and the tools that drive the page act on that browser too, or on Nook's own browser (Agents › Browser) while the session has no page open. Allows `https://` and local `http://` (`localhost`, `127.0.0.1`, `*.localhost`). | Local pages: immediate · Any other site: requires approval once per site per session (unless the session has full access), because whatever the agent puts in an address leaves this Mac |
| `browser_read` | Returns page title, URL, visible text, and console errors/warnings since page load. | Immediate |
| `browser_screenshot` | Captures a JPEG screenshot of the page for layout verification. | Immediate |
| `pull_request_create` | Pushes the branch and opens a pull request via your connected GitHub account (or opens the GitHub compare URL). When the repository has a pull request template, a description that leaves out one of its sections, leaves one empty, mixes up their order, or (where the template allows "None") neither links an issue nor says "None" goes back to the agent with what to fix, before you see it. `workspace_info` lists the template's sections. `labels` are added once it exists (on a forge that has labels; they are listed on the approval card). `worktree` opens it from another worktree of the same repository (its path or branch); anything `git worktree list` of the caller's repository does not name is refused. | Requires approval when the agent proposes it on its own. Opens without asking when you asked the session for a pull request yourself (Nook reads your own messages since the session's last pull request; messages from other agents and a delegated session's brief do not count), or when the session runs with **Allow everything** |
| `session_start` | Starts 1 to 20 new top-level sessions in one call (`BridgeSessionArguments.start`). Without `folder` they work beside the caller in its own folder or worktree; `folder` names another; `worktree` or `base` (`origin/main`) gives each a worktree of its own; `scratch` a new folder without a project. A session another session starts runs on the caller's own agent, account and model (Auto when the caller is on Auto) unless it names others; a different agent, or a script, gets the model the composer would use in that folder. Each item of `sessions` has its own `task`, `title`, `agent`, `model`, `plan`, `account` (a profile id or its label, as `orchestrator_capabilities` lists them; default: the agent's first connected account) and `rights` (default `ask`; never more than the caller's, and only what the agent offers); without `task` a session starts idle under its `title` and waits for your message. One approval card covers the call, `client_request_id` makes a retry start nothing twice, and the answer lists each session's id, `nook://` link, folder and branch. The new session's timeline opens with who started it (`NewRunConfig.startedBy`). Used by `nook start`. | Requires approval, unless the session runs with full rights |
| `session_send` | Sends another session a message, framed as another agent's words. `mode`: `queue` (default, after its turn), `auto` (steers a running turn the agent can take, otherwise as `queue`), `steer` (only into the running turn) or `restart` (stops the turn and sends this right after; `WorkspaceManager.deliver`). It never takes the user's `/clear`. | Requires approval, unless the session runs with full rights |
| `session_wait` | Waits for up to eight sessions until any one (`mode: any`) or all of them are done with their turn or ask the user something, at most `timeout_seconds` (default 45, at most 840); returns each session's state and last answer. | Immediate |
| `orchestrator_capabilities` | Lists which agents Nook can spawn for delegated subtasks, available models, and current session permissions. | Immediate |
| `delegate_task` | Delegates a focused subtask (`research`, `review`, `design`, `test`, `implementation`) to a child agent session visible beside the parent. | Requires approval (unless session has full access); disabled in Plan mode |
| `workflow_run` | Starts a durable workflow (saved, from nook.json, or inline steps) in the caller's folder and returns its progress; `run_id` alone reads a run. Takes `output_schema` per agent step (see Workflows). | Requires approval (unless session has full access); disabled in Plan mode |
| `task_status` | Returns status (`queued`, `running`, `waiting`, `completed`, `failed`, `cancelled`) and latest output of a delegated task. | Immediate |
| `task_wait` | Waits for up to eight delegated tasks until any one (`mode: any`) or all of them (`mode: all`) have finished or ask a question, at most `timeout_seconds` (default 45, at most 840). Returns each task's state and which are settled; tasks keep running after a timeout and wake the parent when done. | Immediate |
| `task_cancel` | Cancels a delegated task and any subtasks it spawned. | Immediate (disabled in Plan mode) |
| `session_read` | Reads a summary of another Nook session (prompt, answer, commands, changed files) for `@`-mentions. | Immediate |
| `session_search` | Searches the user's sessions (titles and timelines, `TimelineSearch`), most recent first, and returns each matching session with its id and a few excerpts; `session_id` searches one, `include_archived` adds archived ones. A full-text index in `runs.sqlite` (FTS5, trigrams of the folded text of each event, contentless and without positions: a seventh of the size, `RunEventLog.sessions(mentioning:)`) first names the sessions that may mention the text, so every session is searched, not only the newest 300; timelines open in Nook are always searched too. Without FTS5, or for a query under three characters, the newest sessions are read as before. | Immediate |
| `session_organize` | Pins or unpins, settles or reopens, snoozes (`until`: hour, evening, tomorrow) or wakes, archives or unarchives, marks unread or read one session: the same actions as the Agents list (`InboxStore`, `FinishedSessions`, `SessionVisits`). A session that works or waits cannot be settled, snoozed or archived. | Requires approval, unless the session runs with **Allow everything**; disabled in Plan mode |
| `session_questions` | Lists (`action: list`) and reads (`read`) the questions other sessions wait on, with their options, and answers one (`answer`, checked against the question's options). Permission requests are not questions and never show here. The answered session's timeline says who answered. | List and read: immediate (also in Plan mode) · Answer a task the caller delegated: immediate · Any other answer: requires approval, unless the session runs with **Allow everything**; disabled in Plan mode |
| `render_page` | Shows an HTML page (`html`, `title`, `height` 80–1200, at most 512 KB, at most 24 per session) inline in the caller's own timeline: a chart, a diagram, a mock-up. Instead of `html` the agent may give `path`: an `.html` file in its working directory (`RenderedPageFile`). Nook reads it once and embeds the local stylesheets, `@import`s and scripts inline and the images, fonts and media as data: URLs (at most 2 MB each, 6 MB for the page); every file is resolved through its symlinks and must lie inside the working directory, and what does not, is missing or too large is left out and named in the reply. Not for sessions on another machine. Kept as a file with the session (`RenderedPage`, removed with it) and drawn by `RenderedPageRow` in a sandboxed frame (`allow-scripts` only) under the MCP app policy with no declared origins, so nothing loads or connects; the web view has no message handler and cancels every navigation, and exists only while its row is on screen and Nook is not saving energy, so a page that animates costs nothing out of sight. Only for sessions Nook runs. `show_chart` stays Nook Chat's own. | Immediate (disabled in Plan mode) |
| `session_suggest` | Offers the user a side task as a new session (`title`, `prompt`, `summary`, optional `agent` and `worktree`), as Claude's "New session" card: a card in the caller's own timeline with Start (a new session beside it, same project, same agent and account unless `agent` names another), Do it here (the prompt goes to this session as your next message), Options (the new-session composer on that project's draft, filled in) and ×. Needs no approval because nothing starts until you choose; the agent is told not to wait (`SessionSuggestion`, `SessionSuggestionCard`, `AppModel.chooseSuggestion`). Not offered to sessions on another machine |
| `browser_snapshot` | Lists the links, buttons, fields and headings on the page, each interactive one with a ref (`e7`) for `browser_click` / `browser_type`. Password values are never shown. | Immediate |
| `browser_click` | Clicks one element by ref, CSS selector or visible text. | Local pages (`localhost`): immediate · Other sites: requires approval (unless the session has full access); disabled in Plan mode |
| `browser_type` | Types into one field (replace or append, optionally submit its form), firing `input`/`change` so frameworks notice. The typed text is never written to the audit log. | Same as `browser_click` |
| `browser_wait_for` | Waits until text or a selector appears (or is gone), at most 30 seconds. | Immediate |
| `list_scheduled_tasks` | Lists scheduled tasks for the caller's folder or session (`all: true` for every task) with schedule, target, rights, next and last run. | Immediate |
| `schedule_task` | Proposes a scheduled task: every N minutes, at a time on chosen weekdays or once (`once_at`), in a new session in a folder or as a message to this or another session (`target`, `session_id`), continuing its conversation or fresh each run (`conversation`). Rights are `ask` or `acceptEdits`, never `bypass` and never more than the caller. Deduplicated by `client_request_id`. | Always requires approval; disabled in Plan mode |
| `update_scheduled_task` | Proposes a change to a task's title, prompt, schedule, rights, target (moving it to a new session in a folder, this session or another session), conversation mode or on/off state; the card shows the task after the change and before it. | Always requires approval; disabled in Plan mode |
| `run_scheduled_task_now` | Runs a task once with its own prompt; returns `started`, `busy` or `not available`. Deduplicated by `client_request_id`. | Always requires approval; disabled in Plan mode |
| `watch_pull_request` | Turns on the session's existing pull request watch (GitHub / GitLab, see `WorkspaceManager.watchPullRequest`): news goes to the timeline, and failed CI (also a check that fails after another one already did), a merge conflict with the base branch (also one already there when the watch starts), reviews and comments wake the agent with a message. While the agent works that message waits in the queue; failed checks or a conflict solved in the meantime, or a merge or close, take it out again (`PullRequestNews.stillNeeded`), also in a last look just before it goes out. Kept with the session across restarts; `stop: true` ends it. Sessions Nook started only. | Immediate (disabled in Plan mode) |
| `get_pull_request_status` | Reads state, CI with failed checks, each reviewer's verdict, the comment count and whether an open one has merge conflicts, via the same snapshot as the watch. Review and comment texts are left out. | Immediate |
| `pull_request_ci_logs` | Reads the failed checks of a pull request (default: the open one of the caller's branch; or `url`, `number`/`repository`) and returns, per failed job, the part of its log where it went wrong: timestamps and colours out, from 25 lines before the first error line to 10 after the last (the last 60 lines when no line reads as an error), the middle cut past 6,000 characters, at most six jobs and 20,000 characters per answer (`CIFailureExcerpt`); `check` narrows it by name. A check that is not the forge's own CI gets its own report or what it says. Logs are read on GitHub, GitLab, Azure DevOps and Bitbucket Cloud (see the CI table in [INTEGRATIONS.md](INTEGRATIONS.md)); on Gitea, Forgejo and GitCafe the tool says the forge gives no job logs and names the failed checks. | Immediate (also in Plan mode) |
| `pull_request_rerun_checks` | Runs the failed CI jobs of a pull request again (GitHub: `rerun-failed-jobs` per Actions run; GitLab: each failed job; Azure DevOps: the build's failed jobs). | Always requires approval, whatever the session's rights; the card is red for a pull request that is not the session's own (in the repository the session's folder pushes to, its head the branch the session is on in that same repository, never a fork's); disabled in Plan mode |
| `pull_request_update` | Changes a pull request through the page's own actions (`PullReader`): `add_labels` / `remove_labels` (`labels`), `ready`, `draft`, `request_reviewers` (`reviewers`), `merge` (`method`; only when the quick merge's rule allows it, at the head Nook read), `close`. A forge without the feature, or a pull request in the wrong state, gets a refusal in words; labels it already has are not sent again. | Always requires approval, whatever the session's rights; the card is red for `merge`, `close`, or a pull request that is not the session's own; disabled in Plan mode |
| `request_secret` | Asks for a named secret. The card shows the name, the agent's reason and, with `url`, a button that opens the page where the secret is found or made (http or https only). On **Allow** Nook takes the value kept under `agent-secret.<name>` in its keychain (`SecretStore`) or asks you to paste one (optionally keeping it); a value that is a 1Password reference (`op://vault/item/field`) is read with the 1Password CLI at that moment and kept in memory only. By default (`delivery: "file"`) the value goes to a private file (`SecretFiles`: `~/Library/Application Support/Nook/agent-secrets/<session>/<name>`, folder `0700`, file `0600`, written with `O_EXCL | O_NOFOLLOW` and renamed into place) and the agent gets only the path, to use as `"$(cat '<path>')"`; the value never enters its transcript. Files go after 24 hours, when the session is archived or deleted, when Nook quits and at the next launch. With `delivery: "value"` the card warns first and the value comes back between `<nook-secret>` markers that Nook's timeline replaces. The audit entry records the name and how it was delivered, never the value. | Always requires approval; disabled in Plan mode; not for sessions on another machine |
| `nook_tools` | Lists Nook's own tools, the same set Nook Chat uses: messages in every chat app (`chat_inbox`, `chat_send`, `whatsapp_send`…), music (`search_music`, `play_music`, `media_control`), calendar, reminders, notes, mail drafts, contacts, connectors and the user's agent sessions. One line per tool grouped by source; `tool` gives its full description and argument schema, `query` filters. Sources the user keeps on this Mac (Settings › Privacy) are left out. | Immediate |
| `nook_use` | Runs one of those tools exactly as Nook Chat would. Read tools answer directly (results filtered by the privacy level); action tools are checked like a plan step (`AppModel.actionProblems`), shown as an approval card with the step and every argument, and then run by the plan runner (`AppModel.perform`), with its audit entry and duplicate check. | Read tools: immediate (also in Plan mode) · Action tools: always require approval, whatever the session's rights; disabled in Plan mode |
| `nook_chat_list` | Lists the user's Nook Chat conversations: id, title, whether Nook is answering, last message. | Immediate |
| `nook_chat_read` | Reads a Nook Chat conversation: questions, answers, and proposed actions with how they ended. An answer built from a source kept on this Mac is replaced by a note. | Immediate |
| `nook_chat_send` | Writes in Nook Chat (a new conversation, or `conversation_id` to follow one up) as the agent, not as the user: the chat shows the agent's name and the brain is told it is an agent's request. With `wait` (default) it returns Nook's answer; actions Nook proposes still wait for the user in Nook Chat. | Requires approval, unless the session runs with **Allow everything**; disabled in Plan mode |
| `chat_list` | Lists the user's chats in every chat app Nook links or reads (WhatsApp, Messages, Telegram, Slack, Teams, Signal, Instagram, Messenger…), newest first with unread counts and the newest message, and names the apps `chat_send` can write in; `app` narrows it, `query` searches every chat's messages (the user's own too). Runs Nook's `chat_inbox` through `nook_use`. On Windows and Linux: WhatsApp (`whatsapp_live`, `search_whatsapp`). | Immediate (also in Plan mode) |
| `chat_read` | Reads one chat's latest messages by its name (`chat`, `app`, `limit`), the user's own included. A name that fits several chats lists them instead. | Immediate (also in Plan mode) |
| `chat_send` | Sends a message from the user's own account to an existing chat (`to`, `app`, `message`), through the same route and checks as the Chats tab and Nook Chat (`chat_send`, or `whatsapp_send` on Windows and Linux): an app Nook can only read is refused with that reason. | Always requires approval with the exact text, whatever the session's rights; disabled in Plan mode |
| `take_over_screen` | Asks for the user's screen with a reason. On **Allow** that session holds the screen for `minutes` (default 10, at most 30) or until **Stop** in the notch, one session at a time and never while Nook takes over a task itself. Meanwhile it uses `read_ui`, `look_ui` (with the window's picture) and `control_ui` through `nook_use`: Nook's violet cursor shows where it acts and the notch shows each step. A step that pays, orders, sends, deletes, books or signs gets its own card (`TakeoverPolicy.checkpoint`); card and social security numbers are never typed. `stop: true` gives the screen back. Refused when the user keeps the screen on this Mac. | Always requires approval, whatever the session's rights; disabled in Plan mode |

While an agent drives a browser (`browser_open`, `browser_click`, `browser_type`; `browser_snapshot` and `browser_wait_for` keep it going), every place that shows that browser's page (the side panel, Agents › Browser, the popup window and the corner of the chat) shows it: the page's edges glow and breathe in the colors of that agent's logo (`AgentLogo.colors`: Claude's orange, Gemini's blue and violet, Antigravity's three colors, a letter's color for an agent without a mark), and a pill at the bottom names the agent with a **Stop** button (`BrowserTakeoverOverlay`, state in `BrowserStore.drivenBy`). The glow goes 20 seconds after the agent's last step, or at once when you type an address yourself. **Stop** halts the page and refuses the agent's next `browser_open`, `browser_click`, `browser_type` and `browser_wait_for` in that browser with a message telling it to stop (`BrowserStore.agentsStopped`), until you press **Allow again** on the page. Reading (`browser_read`, `browser_screenshot`, `browser_snapshot`) stays allowed.

## Nook Itself (`nook_tools`, `nook_use`, `chat_*`, `nook_chat_*`)

Agents and Nook Chat share one set of tools (`AppModel.allTools`), in both directions:

- **Agent → Nook.** `nook_use` runs any of Nook's tools an agent may use (`WorkspaceBridge+Nook.swift`): send a message in WhatsApp, Messages, Telegram, Slack, Teams or the chat helper's networks, search and start music, add an event or reminder, read GitHub or Notion. Left out: Nook's own terminal and browser tools (the bridge has its own), taking over the user's windows (`take_over`, `read_ui`, `control_ui`), and chat-only tools (`show_chart`, `update_plan`). Agents run on a model outside this Mac, so the sources the user keeps on this Mac never reach them, whatever brain Nook Chat runs on, and what comes back is filtered by the privacy level.
- **Agent → the user's chats.** `chat_list`, `chat_read` and `chat_send` (`BridgeChats`, `WorkspaceBridge+Nook.swift`) give every chat app Nook links one shape for agents: one list across WhatsApp, Messages, Telegram, Slack, Teams and the chat helper's networks, one way to read a chat, one way to answer it. They run Nook's own `chat_inbox` and `chat_send` through `nook_use`, so the privacy filter, the sources kept on this Mac, the approval card with the exact text and the audit log are the same as for any Nook action; an assistant in another app (remote MCP) gets them only at the **Full** level. Together with `nook_chat_*` and Nook Chat's own agent tools this closes the circle: an agent can read a chat, ask Nook about it, and answer it, and Nook Chat can hand work to an agent and message it.
- **Agent → Nook Chat.** `nook_chat_read` and `nook_chat_send` let an agent follow up a conversation the user had with Nook, or ask Nook something about the user's calendar, mail or chats.
- **Nook Chat → agents.** Nook Chat has `list_agent_sessions`, `read_agent_session`, `message_agent_session` and `start_agent_session` (`AppModel+AgentSessionTools.swift`, source `agents`). Reading uses the same summary as `session_list` / `session_read` (`WorkspaceManager+Digest.swift`); messaging and starting are actions the user approves in the chat's plan. A session starts with the user's default account, model, effort and rights for that agent, only in a project folder the user worked in before, or with `scratch` in a new folder without a project; `title`, `worktree` and `base` work as for `session_start`, its timeline says it was started from Nook Chat, and the answer carries its `nook://` link. `message_agent_session` takes the same `mode` as `session_send`. `list_remote_machines` and `add_remote_machine` (an action the user approves; it saves the machine and runs the same connection test as Settings › Machines) cover the machines sessions can run on over SSH, and `start_agent_session` with `machine` starts a session in a folder there. A password never goes through a tool: when a machine needs one, the user types it in Nook (`RemotePasswordField`), and starting there fails with that instruction until they have. Coding agents get these tools through `nook_use` like every other Nook tool.
- **The screen.** An agent can hand a whole task to Nook with `nook_use` `take_over` (Nook does it on this Mac with its own checkpoints; the agent gets the summary, so this also works when the screen is kept on this Mac), or ask for the screen itself with `take_over_screen` and work with `read_ui`, `look_ui` and `control_ui` (`WorkspaceBridge+Screen.swift`).
- **Music.** `search_music` and `play_music` (`AppModel+MusicTools.swift`) use the Music tab's search (Spotify's Web API when connected, otherwise the Music library) and play a track by id or by the best match; `media_control` keeps pausing and skipping.

Every coding agent gets these tools: they are part of the bridge, which every agent Nook runs (and every agent linked in Settings › Automation) receives.

## Multi-Agent Delegation (`delegate_task`)

Delegation rules are implemented in `Delegation.swift` (pure Foundation, tested in `DelegationTests`):

- **No privilege escalation:** Child sessions inherit the parent's mode and permissions (or a narrower subset); requests for broader permissions are refused. A parent in Plan mode cannot spawn an Agent-mode child.
- **Scoped context:** The child session receives only the explicit task prompt and role—never the parent's full conversation history.
- **Bounded depth:** Maximum delegation depth of 2 levels and at most 4 concurrent child tasks per session.
- **Cascading stop:** Stopping a parent session automatically stops all of its active child tasks.
- **Child does the work:** Every child is told to do the task itself, start no subtasks unless its brief asks, and end with a short report, because that report is all the parent reads (`DelegationPolicy.childNote`).
- **Results and questions come back:** A task the parent did not wait for sends its result to the parent as a message when it ends (with the branch to merge for a worktree task), and a question it asks once, so the parent answers it with `session_questions` or asks you. Agents are told not to poll.
- **Main thread:** The **Main thread** switch in the composer (new and running sessions) makes the session an orchestrator: it hands self-contained work to delegated tasks, starts independent ones together and combines their reports, so its own conversation stays small. The agent hears of the switch once, with your next message; its system prompt does not change, so the prompt cache stays warm. Tasks at work, asking something, or ended since your last message show above the composer; click one to open it. After a compaction your next message tells the agent again. On the iPhone a new session can start as a main thread, and a session's menu turns it on or off.
- **No two writers in one folder:** A child in Plan mode always shares the parent's folder. A child that may change files shares it too, unless another such child of the same parent is already working there: then it gets a git worktree of its own, on a branch from the parent's branch (`DelegationPolicy.placement`). The parent can choose with `isolation` (`shared` or `worktree`). The result of a worktree task names its `worktree` and `branch` and tells the parent to merge that branch.

## Typed results (`output_schema`)

`delegate_task`, `session_start` and a workflow's agent, fan-out and join steps take an `output_schema` (a JSON Schema
object, at most 16 KB). The child is told to end its final message with one ```json block that matches it
(`OutputSchema.instruction`). When a turn ends well, Nook checks the last message (`OutputContract.evaluate`, called from
`turnDidFinish` before anyone hears the turn ended): the last fenced block that parses, else the whole reply, else the
last balanced `{…}`/`[…]`. The supported keywords are `type` (also a list), `properties`, `required`,
`additionalProperties`, `items`, `enum`, `const`, `minItems`/`maxItems`, `minLength`/`maxLength`, `minimum`/`maximum`,
`anyOf`, `oneOf`, `allOf`; others are ignored. A reply that does not match goes back to the child **once** with every
problem by path (`$.issues[0].file: missing…`) and the schema, queued for right after the turn, so the task still reads
as working and a delegating parent hears only of the corrected answer. The caller then gets `result` (the parsed value)
in `task_status`, `task_wait`, `session_wait`, the wake message and the workflow step, or `resultError` with the problems
after the retry also missed. The contract is kept on the session (`WorkspaceRun.outputContract`), so it survives a
restart.

Where the agent has a native option it is used as well (`ProviderCapabilities.structuredOutput`): Claude Code starts with
`--json-schema` (checked with Claude Code 2.x: it works with `-p` and stream-json input, and the value comes back as the
result's `structured_output`, which Nook writes into the timeline when the reply lacks it); Codex app-server gets
`outputSchema` on each `turn/start` while the result is owed. It holds the final message to the schema; `codex exec`
(the fallback transport) relies on the instruction. Gemini CLI, OpenCode, Cursor, Grok, Antigravity, Pi and the ACP
agents have no schema option for a coding session: the instruction and Nook's check carry it. Claude Code's flag lasts as
long as its process, so a session that owes a result keeps answering in that shape until its process restarts.

## Workflows (`workflow_run`)

A workflow is a saved list of steps that Nook carries out by itself and keeps on disk after every step, so it goes on
after Nook restarts (`AgentWorkflow`, `AgentWorkflowEngine` in `AgentWorkflow.swift`, Foundation only and tested in
`AgentWorkflowTests`; `AgentWorkflowRunner` drives it in the app). The step model follows t3code's durable workflows,
kept small for v1: linear steps, a fan-out with its join, and questions.

| Step | JSON | What it does |
|------|------|--------------|
| Agent prompt | `{"id": "plan", "prompt": "Plan {{input}}"}` | A new session in the workflow's folder; `worktree: true` gives it a new worktree, `session: "<earlier step id>"` goes on in that step's session; `agent`, `model`, `plan`, `output_schema`. It waits for the session's turn to end unless `no_wait: true` |
| Wait | `{"wait": ["a", "b"]}` | Waits for the named earlier steps (empty: every earlier step that did not wait) |
| Question | `{"ask": "Ship it?", "options": ["Yes", "No"], "stop_on": ["No"]}` | Asks you; the answer is the step's result. An answer in `stop_on` ends the workflow there. No options: a free answer |
| Shell | `{"shell": "make test"}` | Runs in a visible terminal in the workflow's folder; its output (the last 8,000 characters) is the result, a non-zero exit fails the step. Never filled in from earlier results |
| Fan-out | `{"fan_out": ["security", "speed"], "prompt": "Review {{item}}", "concurrency": 2}` | One session per item (at most 12), at most `concurrency` (1–4, default 2) at a time; a free place starts the next item. The result is a JSON array when every item returned a typed result |
| Join | `{"join": "Combine: {{results}}"}` | The results of the fan-out before it; with text, an agent combines them |

Prompts take `{{input}}`, `{{item}}` and `{{steps.<id>.result}}`. A step fails the run (the rest is skipped) when its
session fails, is stopped, returns no matching typed result, or its command fails.

**Durability.** The run (the workflow as it was when it started, every step's state, session ids and results) is written
to `~/Library/Application Support/Nook/workflows/runs/<id>.json` after every change. After a restart
(`AgentWorkflowEngine.resume`) sessions that run are followed again, a session that was asked for but never got an id
starts again (a fan-out item goes back in its pool), a question shows again, and a command whose terminal went with the
last Nook reports its exit code if it wrote one, else fails with a note rather than running twice. Finished runs are kept
for 14 days (at most 50). The runner looks at its sessions every 1.5 s only while a run is active.

**Starting one.** Settings › Automation › Workflows (saved in `workflows/library.json`, edited as JSON, with an example),
**Run workflow: …** in the command palette (your workflows and the open project's), a scheduled task whose destination
is a workflow (the prompt is its `{{input}}`, `ScheduledTaskTarget.workflow`), and `workflow_run` for agents. A project
can bring its own in `nook.json` under `"workflows"` (same shape, plus `name`).

**Attention.** Runs that are active or ended today show above the Agents list (`AgentWorkflowRunsStrip`): name, state,
"3/7", the step it is at; opened, every step with its state, result, the sessions it started (a click opens one), and
Stop or Remove. A question shows on its card with its answers and, while the Agents list is not on screen, in the
panel's corner (`PanelApprovalBar`).

**Rights and trust.** A workflow's sessions use the folder's default agent (or the step's) with at most the starter's
rights: yours from the folder's defaults, the task's for a scheduled task (from outside: ask), the caller's for
`workflow_run`. `workflow_run` shows the whole outline on the approval card unless the caller has full rights, belongs to
the delegation group in Tools per agent, and tells the calling session when the run ends (`AgentWorkflowReport.wakeMessage`),
or waits with `wait: true`; `run_id` alone reads a run. Shell commands of your own workflows run as written; those of a
project's nook.json or an agent's workflow pass the nook.json trust gate command by command (`ProjectScriptApprovals`,
purpose `workflow`). Every start, answer, command and end goes to the activity log.

## Security Guarantees

- The socket directory is `0700` and `bridge.sock` is `0600`, with peer UID verification on every connection (`UnixSocketServer`).
- **A session proves who it is.** Every session Nook runs gets a token of its own (`BridgeTokenFiles`, made per run of Nook, written to a `0600` file in a `0700` folder under Nook's support folder and removed when the session ends or Nook launches). Only the file's path goes on the agent's command line and into its MCP server's environment (`NOOK_BRIDGE_TOKEN_FILE`), so `ps` never exposes the secret to other processes on the Mac; `nook-mcp` and `nook-askpass` read the token from the file and send it as `NOOK_BRIDGE_TOKEN`. A call gets the session's mode and rights only with that token (`BridgeIdentity`); a `NOOK_RUN_ID` without it, or an agent that merely works in the same folder as a session, counts as an agent you started yourself and asks for everything that is not a read. Variables inherited from a parent coding-agent session (`AgentCommand.inheritedSessionVariables`: `CLAUDECODE`, `CLAUDE_CODE_*`, `ELECTRON_RUN_AS_NODE`, `NOOK_*`) are scrubbed before launching any agent or helper.
- **Tools per agent.** Settings › Automation › Tools per agent switches groups of the bridge's tools (`BridgeCapability`: terminal, browser, pull requests, delegating, other sessions, devices, scheduled tasks, secrets, Nook's apps, the screen, pages) off for one agent (`BridgeAccess`). It counts for that agent's sessions in Nook and for the agent linked in a terminal (known by its `--agent` name); a call to a switched-off tool is refused with a message the agent can act on and logged. The MCP servers you add in Settings reach every agent through `nook_tools` / `nook_use` (the "Nook's apps" group): their credentials stay in Nook, reads run directly and actions ask first.
- **Nothing is allowed by default.** `BridgePolicy` lists every tool by name (an exhaustive `switch`), so a new tool cannot be allowed by accident. A tool whose handler does not ask for approval itself (`BridgeTool.asksInHandler`) is asked for centrally before it runs, so an `.ask` verdict can never be skipped.
- **Every decision is logged.** Allow, Always, Deny and In Terminal on any agent's request (hook, session in Nook or bridge), from the notch, the session view, a macOS notification or the iPhone, go to the action log as `agent_approval` with the agent, session, tool, request and where it was decided (`ApprovalAudit`). A bridge request nobody answered is logged as `expired`.
- `CommandRisk` treats a read-only program as read-only only without an option that writes a file or runs a program (`rg --pre`, `sort -o`, `git diff --output`/`--ext-diff`, `tree -o`, `less +cmd`, `uniq in out`); such a call is reviewed.
- Approval cards display the **entire** command or pull request details (repository, head → base branch, title, body) along with `CommandRisk` warnings.
- Agents cannot send arbitrary keystrokes to an existing interactive shell; they can only start tracked commands via `terminal_run` and read output from terminals in their own project directory.
- A session on another machine reaches only the tools `RemoteBridge.allows` lists, on a socket of its own, with a token per run. That token stays off every command line there too: ssh sends it as the first line of stdin, a `/bin/sh` step on that machine reads it and writes it to `~/.nook/bridge-tokens/<run>` (`0600`, folder `0700`) before the agent starts, and only that path reaches the agent's MCP server (`NOOK_BRIDGE_TOKEN_FILE`; `RemoteLaunch.tokenWriter`). The line is never written to the traffic log, an agent without stdin gets `/dev/null` there, and files older than a week go when Nook sets up the machine.
- Agents can only reach secrets kept under the `agent-secret.` prefix, never Nook's own keys and tokens. A secret delivered as a file (the default) never enters the agent's transcript; one asked for with `delivery: "value"` does, in the agent's own transcript outside Nook.
- **sudo.** Every session Nook starts on this Mac gets `SUDO_ASKPASS` pointing at `nook-askpass` (`SudoAskpass`, `0700` in Nook's support folder; parity across Claude Code, Codex, Gemini CLI and every ACP agent through `AgentCommand.spec`/`acpSpec` and Codex's app-server). `sudo -A …` runs it; it sends one JSON line over `bridge.sock` (`{"askpass": {"prompt", "command"}, "cwd", "env"}`) and Nook shows a private card with the command sudo was started with and a password field (never kept). The password goes back on that connection only and the helper prints it to sudo; the agent, the timeline and the action log (which records `sudo` and the decision) never see it. Declined, timed out or without Nook, the helper exits 1. Secrets switched off for the agent, or Plan mode, decline at once. Not offered on the socket for other machines.
- **Pasted secrets.** When a paste into a session's composer (a session Nook runs, a new session, an agent's own session) looks like a secret (`SecretPasteDetector`: known key shapes, private key blocks, `NAME_TOKEN=…` assignments and a lone random token; never hashes, UUIDs, paths, addresses or identifiers), a notice above the box offers **Keep private**: the value goes to a private file and the message carries a `nook-context://v1/secret/<path>` reference, which reaches the agent as the path and how to use it. Not for sessions on another machine.
- **1Password.** Settings › Automation › Secret providers shows whether the 1Password CLI is installed and how it signs in (the 1Password app on this Mac, a service account token, or a Connect server address and token; tokens in `SecretStore`), with a Test button (`op whoami`, or reading a reference you type and dropping the value). References work for `request_secret` values and for MCP server variables and headers.
- A retried call with the same `client_request_id` gets the first answer; a retry while the first call still waits for you gets no second approval card.
- The workspace browser blocks `file://` and custom URL schemes. What it keeps of sign-ins follows `BrowserSignInPolicy` (`BrowserProfiles`): **Ask** (the default), **Keep** or **Forget**, set for all browsers in Settings › Browser and per project in Settings › Projects. Every project, and Nook's own browser, gets a persistent store of its own that no other project reaches; a project's agents can use its sign-ins. While the policy is Ask, the browser writes to that store too, and the first sign-in (a password sent from a form, `BrowserSignInScript`) asks above the page whether to stay signed in: Keep stores the answer where the question came from (the project's own row if it set Ask itself, otherwise the setting for all), Don't keep empties the store, Later asks again next time. A store that was never kept is emptied at the next launch. Forget uses one ephemeral store, so nothing reaches the disk. Sessions on another machine always forget.
