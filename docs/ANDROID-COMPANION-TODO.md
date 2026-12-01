# Android companion: what is left

The Android app is the same companion as the iPhone app (see [COMPANION.md](COMPANION.md), *Android*). This page lists
what still has to happen before the two work alike everywhere: first what only the owner of the project can do (accounts,
keys, a real phone), then what is still to be built.

## For the owner

These need an account, a key or a device, so they cannot be done from a cloud session.

### 1. A Firebase project for push notifications

Android has no APNs: a notification that reaches a phone whose app is closed goes through Firebase Cloud Messaging (FCM).

1. Create a project in the [Firebase console](https://console.firebase.google.com) (any name, for example "Nook").
2. Add an **Android app** to it with the package name `nl.imdigital.nook` (the `identifier` in
   `apps/tauri/src-tauri/tauri.conf.json`).
3. Download **`google-services.json`** and put it in `apps/tauri/src-tauri/gen/android/app/`. This file is not a secret:
   it only names the project, and it may be committed.
4. In *Project settings › Service accounts*, create a **private key** (a JSON file). This one **is** a secret: never commit
   it and never paste it into a chat. It goes into the relay as a secret (step 2).

### 2. The key in Nook's relay

Pushes to iPhones already go through the relay worker (`apps/relay`, see `apps/relay/README.md`, *Push through the
relay*), which holds the APNs key. Android pushes will go the same way.

1. Add the service account JSON from step 1.4 to the worker as a secret, for example
   `npx wrangler secret put FCM_SERVICE_ACCOUNT` in `apps/relay`, and paste the file's contents when asked.
2. Deploy the worker as you do now.

Until this is done the Android app keeps its current behaviour: notifications only while the app runs. The code for
the rest is in place: the app asks Firebase for its token once `google-services.json` is there (`NookPush.kt`), gives
it to every paired Mac, and the Mac sends that phone's pushes through the relay (see `apps/relay/README.md`, *Android*).

Your Mac must use a relay for this (Settings › iPhone › *Away from home*): an Android phone's notifications always go
through it, since only the relay holds the Firebase key.

### 3. Try it on a real Android phone

Nothing on Android has run on a real device yet. The APK is built by CI (job **Android** in `.github/workflows/tauri.yml`)
on every push to `main`; it is unsigned, so allow installing from unknown sources.

Check, and report what fails:

- [ ] Pair by scanning the QR code from Nook › Settings › iPhone companion on the Mac (camera permission asked).
- [ ] After pairing the app opens on the Nook tab; the tabs, counts and the orb's menu work.
- [ ] A session's conversation follows live while the app is open; it catches up after the phone sleeps.
- [ ] Allow / Deny, deny with a reason, answer a question, Steer now and After this turn.
- [ ] New session, with Plan first, a model and a worktree.
- [ ] Changes: pick lines, comment, the comment lands in the message.
- [ ] Pull requests: list, detail, files, a line comment, a review, Merge, Work on this.
- [ ] A picture from the gallery goes with a message (the picker opens, the picture shows on the Mac).
- [ ] Dictation: the microphone permission is asked once, words land in the field, the language menu (touch and hold).
- [ ] Chats: a WhatsApp chat can be answered, also as a reply to a message; other chats say how to answer them.
- [ ] The back button closes menus, sheets and screens before leaving the app.
- [ ] Share text from another app to Nook: it offers New session, Ask Nook or a session.
- [ ] Settings › Nook on this phone opens Nook's own app; the phone icon in its tab bar goes back to the companion.
- [ ] Touch and hold the app icon: New session, Ask Nook, Answer a chat and the sessions that need you.
- [ ] The two widgets (Agents, Limits) on the home screen; a row opens its session.
- [ ] A notification (after step 1 and 2): Allow, Deny and Reply act on the right Mac.
- [ ] A tablet, or the phone on its side: the list beside what you opened.
- [ ] Away from home with the Mac's relay on: the menu says "Connected through your relay".

### 4. A signing key (when you want to hand the APK out)

CI builds an unsigned APK. To publish it (Play Store or a download), create an upload key once (`keytool -genkey …`)
and add it to the repository's GitHub secrets; then the Android job can sign the release build. Not needed for testing.

## Still to build

What the iPhone app does that the Android companion does not yet. Each follows the iPhone's code and copy.

- **Push from Nook on Windows and Linux** to an Android phone: the Mac sends through the relay, the Tauri app's server
  does not push through a relay yet (and accepts only Apple tokens).
- **Allow, Deny and Reply without opening the app**: a notification's buttons now open the app, which acts and shows the
  session; the iPhone acts in the background.
- **Live Activities on Android**: an ongoing notification for the agents that work, updated by the Mac's pushes.

### What the iPhone gained in its parity pass with the Mac

The iPhone companion now has these (see *COMPANION.md*); the Android views in `apps/tauri/src/views/companion` still need
them, on the same protocol:

- Drafts kept per session, Nook chat, chat and New session (`apps/ios/Core/PhoneDrafts.swift`).
- The card at the end of a session: usage limit with its reset, failed turn with *Retry*, settled with *Reopen*.
- The queue's *Edit*, *Move up/down* and *Send now* (`SessionAction.editQueued`, `moveQueued`, `sendQueuedNow`).
- The suggested next message (`SessionDigest.nextPrompt`) and what Nook could do next (`suggestion` on sessions, Nook
  chats and chats; `suggestionAct`).
- Lineage: the *Lineage* menu and the strip of working sub-threads (`SessionDigest.lineage`, `history` with `items`).
- Nook's composer choices: model, access and sources (`nookComposer`, `nookComposerSet`).
- Find in a conversation, and the changed-files card under a turn (`apps/ios/Core/PhoneTurnChanges.swift`).

### What the iPhone gained for the Mac's own work

On the same protocol, the Android views still need:

- The dev server's page: `servers` and `preview` (`PreviewRequest`, `PreviewAnswer`, `PreviewPolicy`), *Preview* in a
  session's menu with an address bar, back, forward and reload; the web view's requests go through the Mac
  (`apps/ios/NookCompanion/PreviewViews.swift`; on Android a `WebViewClient.shouldInterceptRequest` for the same
  `nook-preview` addresses).

- The git step of a session: `git` and `gitAct` (`GitQuickDigest`), under the conversation and at the top of the changes,
  with the question before a push to the default branch and *View PR* afterwards (`apps/ios/NookCompanion/GitStepViews.swift`).
- Scheduled tasks: `tasks` and `taskAct` (`ScheduledTaskDigest`), the *Scheduled* row on the Nook tab and its page
  (`apps/ios/NookCompanion/ScheduledTaskViews.swift`).
- The calmer layout: the home's glance cards one under the other instead of a sideways row, and the Chats tab's apps in
  one menu chip instead of a second row of chips.

