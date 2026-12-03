# Updating Nook from `main`

Nook is built from its own git checkout, so "a new version" means a pull request that was merged into `main` after the
build you are running. Nook notices that by itself and shows an **Update** button in the panel footer, next to
Settings, on every tab. Installing is always your click.

## How Nook knows which build it is

- `apps/macos/project.yml` writes `NookSourceRoot` (`$(SRCROOT)`), `NookBuildConfiguration` and `NookDeveloperDir` into
  `Info.plist`.
- The **Stamp source commit** build phase (`apps/macos/Config/stamp-source.sh`) adds `NookSourceCommit` and
  `NookSourceBranch` from `git rev-parse HEAD` after `Info.plist` is processed and before Xcode signs the app. It reads
  the checkout, so the Nook target sets `ENABLE_USER_SCRIPT_SANDBOXING: NO` (it is the target's only script phase).
- A build without these keys and without a release stamp (below) never shows the button; Settings › Maintenance › Updates
  says why.

## Checking

`AppUpdater` (`apps/macos/Services/Updates/AppUpdater.swift`) checks 20 seconds after launch, every 30 minutes, after
the Mac wakes, and when the panel footer appears and the last check is over 10 minutes old (not in the first 20 seconds
after launch: the main window opens with Nook, and the launch check follows right after). A check runs
`git fetch --no-tags origin main` in the checkout (the default branch comes from `origin/HEAD`) and counts the
first-parent commits between the build's commit and `origin/main`. Merge commits and squash merges are read as pull
requests (number and title) for the list in the panel. A failed check (offline, no remote) stays quiet and is only
shown in Settings. Automatic checks can be turned off in Settings › Maintenance › Updates; "Check now" always works.

## The button

| State | Footer | Panel |
| --- | --- | --- |
| Update available | Mint **Update** with the number of changes | Merged pull requests (each opens on GitHub), commit range with a compare link, warnings, **Install and restart** |
| Installing | Spinner **Updating…** | The six steps with the current one, what xcodebuild is compiling, elapsed time, **Cancel** |
| Ready to restart | **Restart** | Shown when sessions Nook runs are still working; **Restart now** |
| Failed | Coral **Update failed** | Where it stopped, why, the compiler errors, **Show log**, **Copy errors**, **Try again** |
| Just updated | Mint check | What came in with the update (until you close it) |

The menu bar menu shows the same state as one line that opens the panel.

## Installing

1. **Fetch** `origin/main` again and re-read the checkout.
2. **Update the checkout** with `git merge --ff-only origin/main`. Nook refuses (and says why) when the checkout is on
   another branch, detached, or has local commits on `main`. Uncommitted changes are only set aside with
   `git stash push --include-untracked` when you tick the box, and put back with `git stash pop` afterwards; if they do
   not fit, they stay in the named stash and Nook tells you.
3. **Generate the Xcode project** with `xcodegen generate` in `apps/macos` (found on `PATH`, in Homebrew/Mint folders or
   via your login shell). The iOS project is left alone, so its signing team stays as `./update.sh` set it.
4. **Build** with `xcodebuild -scheme Nook` in the same configuration and with the same Xcode (`DEVELOPER_DIR`) as the
   running build, into Xcode's usual DerivedData, so the build is incremental. Environment variables Xcode injects into a
   debugged app (`DYLD_*` and friends) are removed first.
5. **Install**: when Nook runs from that DerivedData folder, the build already replaced it (the linker and codesign write
   new files, so the running process is unaffected). A copy elsewhere, such as `/Applications`, is swapped: the new app
   is copied next to it with `ditto`, the old one moved aside, the new one moved in, and the old one put back if that
   fails. The old one is kept for a rollback (below).
6. **Restart**: a small `/bin/sh` loop waits for Nook to quit and opens the app again. If sessions that Nook runs are
   still working, Nook waits for you to press **Restart** (they stop on restart and can be resumed afterwards).
   The new build opens the main window on the screen you clicked **Install** (or **Restart**) on: the main window's
   screen when it had the keyboard, else the screen under the pointer (the notch's panel).

Every step's output goes to `~/Library/Logs/Nook/Update-<date>.log`. The start and the outcome of every install are
written to the action log (`audit` table, tool `app_update`). Cancelling stops the running command; what already
happened stays (a fast-forwarded checkout simply means the next install only builds).

## Rollback when the new build does not start

An update that swapped the app (step 5, or a release install) keeps the previous app in
`~/Library/Application Support/Nook/Rollback/Nook.app` instead of deleting it, and puts the new build **on trial**
(`UpdateTrial.swift`, `UpdateTrialRunner.swift`; the record is `update-trial.json` next to it):

1. The relaunch script waits until the old process is gone, then copies `nook.sqlite` with its `-wal` and `-shm` to
   `Rollback/database`, so the snapshot is consistent and taken before the new build can migrate anything.
2. The new build marks each launch as running before anything opens the database (`main.swift`). After a minute of
   normal running it commits: the kept app and the snapshot are removed. A normal quit before that does not count.
3. If a launch of the new build ended in a crash before it committed, the next launch restores: the database snapshot
   goes back first, then the previous app replaces the new one, the previous app starts, and the new process exits. A
   restore that was interrupted is finished by whichever build starts next.
4. The previous build then shows **Update failed** in the footer with what happened, and writes `rolled back` to the
   action log (`app_update`).

A build that runs in place from Xcode's DerivedData keeps no previous app, so it has no trial. A build that crashes
before `main.swift` runs (a missing library) cannot roll itself back; download the previous release by hand then.
Sessions Nook runs are not resumed automatically after an update restart (they can be resumed by hand, as before).

## Release builds (the .dmg and .zip)

A build downloaded from [GitHub Releases](https://github.com/IAMichan/nook/releases) has no checkout to rebuild. The
release workflow (`.github/workflows/release.yml`) removes the source stamp and writes `NookReleaseVersion` (the full
version, `0.3.0-beta.2`) and `NookReleaseRepository` (`owner/name`) into its `Info.plist` instead, plus the public key
`NookUpdatePublicKey` from the repository variable `NOOK_UPDATE_PUBLIC_KEY`. Such a build updates itself from the
releases, behind the same footer button (`ReleaseUpdateCore.swift`, `AppUpdater`):

- **Checking** asks `api.github.com/repos/<repository>/releases` 20 seconds after launch, every 4 minutes, after the Mac wakes and when the footer appears. Each request after the first sends the last
  `ETag` (`If-None-Match`), so an unchanged list is a `304` that does not count against GitHub's rate limit. Drafts are
  never offered. Versions compare like SemVer (`0.3.0-beta.2` < `0.3.0-beta.10` < `0.3.0`).
- **Release channel** (Settings › Maintenance › Updates, `UpdateChannel`): **Stable** takes regular releases only,
  **Beta** also pre-releases (a tag with a suffix, or a release GitHub marks as pre-release). Until you pick one, a beta
  build follows Beta and a regular release Stable; the choice is saved as `nook.updates.channel` and checks right away.
  Only versions above the running one count, with one exception: a beta you move to Stable is offered the newest
  regular release also when that is older (**Back to stable**, `ReleaseCandidate.downgrade`), so you can leave the beta
  without waiting for the next release. Nothing installs it on its own and the phone cannot start or finish it: it waits
  for your click in the panel, and the channel cannot change while it is under way. It is never offered as a download by
  hand (a release without a signature, a build without a key, a copy a package manager installed).
  Before the point of no return Nook copies every file directly in its data folder and in `workspace` (the databases
  with `VACUUM INTO`, the session history, the JSON files; not models, caches or logs) to
  `Backups/before-<version>-<time>` in the data folder, and keeps the three newest copies (`DowngradeBackup.swift`,
  `nook_core::updates::backup`). A file SQLite cannot read (a damaged database moved aside) is copied as it is. When the
  copy fails, Nook does not go back. The Mac copies before it swaps the app; Windows and the AppImage copy after agents
  stopped, right before the setup starts; a `.deb` copies before the package goes in. An install that waited for
  Restart copies again then, so the copy also holds what was written while it waited. An older build leaves tables and
  fields it does not know alone, but may rewrite a settings file without them; the copy is how you get them back.
- **Installing** shows four steps: **download** `Nook-<version>-macOS.zip` and `Nook-<version>-macOS.zip.sig` from
  GitHub; **verify** the Ed25519 signature of the .zip against the public key in this build (CryptoKit), unpack it with
  `ditto`, and refuse an app that is not `nl.imdigital.nook` or whose `NookReleaseVersion` is not the promised version
  (so an older signed .zip renamed as a newer release cannot downgrade you), then `codesign --verify` it; **install**
  swaps the app in place exactly as step 5 above; **restart** as step 6.
- **What's new**: the panel lists the pull requests of every release between this build and the newest one, read from
  the release notes (`* Title by @author in …/pull/N`, GitHub's generated list), newest first. The same list shows once
  after the restart.
- **Progress**: the download step shows how much of the .zip has arrived.
- **Not applied**: before the restart Nook saves which version it installs. When the next launch is still the old
  version (and no rollback explains it), the footer shows **Update failed** saying the update did not take.
- **App Translocation**: opened straight from Downloads or the disk image, macOS runs a quarantined app from a random
  read-only folder, which an update cannot replace. Nook sees that before downloading and offers **Move to
  Applications**: it copies itself to `/Applications/Nook.app` (replacing an older copy), drops the quarantine flag and
  restarts from there. A folder Nook cannot write to fails before the download, not after it.
- A newer release **without a signature**, or a build **without a public key**, is never installed: Settings shows the
  release with a **Download** link instead. Builds up to 0.1.0-beta.2 carry no key and need this one manual download.

### Windows and Linux (the Tauri app)

The Windows setup (`Nook-<version>-Windows-setup.exe`), the `.msi`, the Linux AppImage (`Nook-<version>-Linux.AppImage`) and the `.deb` follow
the same rules with the same key; `nook_core::updates` is the port of `ReleaseUpdateCore.swift` with the same tests.

- `tauri.yml` stamps `NOOK_RELEASE_VERSION` (the full version; the installer's own version has no beta suffix),
  `NOOK_RELEASE_REPOSITORY` and `NOOK_UPDATE_PUBLIC_KEY` into a release build (`updates::this_build`). A CI build has
  none and offers no updates.
- The release's *Attach Windows and Linux* job signs both files with `scripts/sign-update.sh` (OpenSSL 3, the same raw
  base64 keys and `.sig` format as `sign-update.swift`) and uploads `<file>.sig`; *Publish the release* waits for both.
  Without the key the release fails, as it does for the Mac.
- The `.msi` and `.deb` are signed the same way and update themselves too: an `.msi` runs with
  `msiexec /i … /passive /norestart AUTOLAUNCHAPP=True` (Windows asks for administrator rights, as for any per-machine
  install), a `.deb` is installed with `pkexec apt-get install` (or `pkexec dpkg -i` without apt), which asks for your
  password, before Nook restarts. Nook knows a `.deb` by `dpkg-query -S` on its executable and an `.msi` by its place in
  Program Files without the setup's `uninstall.exe`. A Windows copy with neither (unzipped or moved by hand) does not
  update itself: Settings links to the release, as for any other copy Nook did not put there. Running the `.msi` for it
  would install a second Nook in Program Files and leave this one old.
- `src-tauri/src/updates.rs` checks 20 seconds after launch and every 4 minutes (with the same `ETag`), shows an
  **Update** button in the sidebar footer and the details in Settings › Maintenance › Updates (what is new, the steps
  with download progress, Stable/Beta, automatic checks). **Install and restart** downloads the installer and its
  `.sig`, checks the signature, and then:
  - **Windows** (Nook's own setup, recognised by `uninstall.exe` next to `nook.exe`): saves the setup in
    `%APPDATA%\nl.imdigital.nook\Updates`, runs it with `/P /UPDATE /R` (a progress window without questions, the
    shortcuts kept, Nook started again afterwards) and quits. The per-user setup needs no administrator rights, and
    your data stays where it is. The setup (and `msiexec` for an `.msi`) runs under a hidden PowerShell that waits for
    it (`updates::windows_install_waiter`): when it fails or is cancelled (a declined administrator prompt, a file it
    could not replace), it starts the Nook that was there again, so a failed update never leaves you without Nook; that
    Nook then says the update did not take. An `.msi` update has no trial: the rollback runs without administrator
    rights and cannot write Program Files.
  - `~/.nook/nook-hook.exe` and `nook-mcp.exe` (the hook and MCP commands agents call, also from your own terminals)
    are copies of `nook.exe`, not hard links: a hard link shares the file, so a hook or MCP server running from it kept
    `nook.exe` locked and the setup could not replace it. Copies from builds before are replaced once.
  - Uninstalling (not updating) removes the Task Scheduler task that keeps Nook running, which would otherwise try to
    start the removed `nook.exe` every minute.
  - A Windows setup **downloaded by hand** does the same: over an installed copy of the same or an older version it
    updates in place (no "uninstall before installing" page, no folder page, settings and shortcuts kept; WebView2 and
    the finish page as for a new install). It still asks for a downgrade, and it removes an `.msi` install first. To
    tell betas apart, `tauri.yml` stamps the full version (`0.3.0-beta.2`) into the setup (the `.msi` keeps `0.3.0`,
    Linux too, because dpkg sorts `0.3.0-beta.2` above `0.3.0`); every Windows package in CI does the same with
    `<version>-ci.<run>` and checks that a second setup updates in place. Setups from before registered `0.3.0` for each
    `0.3.0` beta and no `NookFullVersion`: over those, a beta of that version counts as the same version. This lives in Nook's copy of Tauri's NSIS template,
    `apps/tauri/src-tauri/windows/installer.nsi` (changes marked `Nook:`); `src/lib/windows-installer.test.ts` fails when
    the Tauri CLI is bumped without copying its new template.
  - **Linux AppImage** (`$APPIMAGE`): writes the new file next to the old one, renames it over it, and starts it once
    this Nook has quit.
- When agents are still working, Nook does not stop them behind your back: the verified update waits as **Ready to
  restart** with a **Restart now** button (as on the Mac). Before handing over, Nook stops the agents and the WhatsApp
  gateway itself and saves their state, because the Windows setup would otherwise close Nook before that ran.
- A verified download is kept until the restart: retrying after a failed restart checks the file on disk again
  instead of downloading it again.
- A receipt (`Updates/receipt.json`) lets the next launch show what came in, or say that the update did not take.

### The update feed

Every downloaded Nook asks for releases every few minutes. GitHub's API allows 60 requests an hour per address without
a login, which an office with several copies behind one address can run out of. So the release workflow's *Publish*
job also writes `nook-releases.json`: the last 30 public releases in exactly the shape of GitHub's API (tag, name,
pre-release, page, date, notes and the files), uploaded to the release marked **Latest** (a beta refreshes it there
too). Nook reads it from `https://github.com/<repo>/releases/latest/download/nook-releases.json`, a static download
without a rate limit, with `If-None-Match`; when it is missing (before the first release that wrote it) or is not a
list, Nook asks the API as before. The file decides nothing on its own: every installer is still checked against its
signature.

### Turning updates off (administrators)

The same two switches on every platform:

| | Mac | Windows | Linux |
| --- | --- | --- | --- |
| Where | A configuration profile for `nl.imdigital.nook` (forced preferences) | `HKLM\SOFTWARE\Policies\Nook` (then `HKCU`), DWORD | `/etc/nook/policy.json` |
| No updates | `DisableUpdates` = true | `DisableUpdates` = 1 | `{"disableUpdates": true}` |
| Stable only | `DisableBetaChannel` = true | `DisableBetaChannel` = 1 | `{"disableBetaChannel": true}` |

`NOOK_DISABLE_UPDATES=1` in the environment turns updates off for one machine or one launch. With updates off, Nook
does not check, shows no button, and Settings says who turned them off; with Beta off, the channel stays Stable and
Settings says so. On Linux a policy file that exists but cannot be read turns updates off (fail closed), so a broken
policy never lets through what it may forbid.

### From the phone

With a paired iPhone (or Android), the phone's home shows a **Nook update** card when the computer has one, with
**Install**, or **Restart now** when the update waits for agents. It needs the pairing's *operate* right and installs
exactly as the button on the computer does. See "Versions" in [COMPANION.md](COMPANION.md).

### Setting up the signing key (once, for maintainers)

1. On a Mac, run `swift scripts/sign-update.swift generate`. It prints a private and a public key (base64 of the raw
   32-byte Ed25519 keys).
2. Add the private key as the repository **secret** `NOOK_UPDATE_SIGNING_KEY` (Settings › Secrets and variables ›
   Actions › Secrets). Keep a copy somewhere safe: losing it means builds already out there can no longer take updates.
3. Add the public key as the repository **variable** `NOOK_UPDATE_PUBLIC_KEY` (same page, *Variables*). It is built
   into every release from then on.

The workflow signs the .zip after notarization (`Sign the update`) and uploads the `.zip.sig`; the script refuses a
private key that does not belong to `NOOK_UPDATE_PUBLIC_KEY`. With either one missing, or without a signing identity
(`MACOS_DEVELOPER_ID_P12` or `MACOS_SIGNING_P12`), the release fails instead of shipping a build that cannot update
itself or that loses its permissions with every update. `Prepare the app` also checks that `Info.plist` carries the
public key. The key pair and the self-signed identity were set up on 2026-11-11; the maintainer's Keychain holds a
backup of each. Builds released before the key existed carry no public key, so
they need one manual download to start updating themselves. Rotating the key works the same way: builds with the old
key then also need one manual download.
