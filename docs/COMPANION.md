# Nook Companion (iPhone)

**Nook Companion** is a lightweight iPhone app that shows which coding-agent sessions on your Mac need your attention, letting you **approve or deny tool calls, answer questions, send follow-up messages, and stop sessions**. With a current Nook on the Mac it can also **start new agent sessions, follow a session's whole conversation, and chat with Nook itself**. It communicates directly with Nook on your Mac over your local Wi-Fi network (or Tailscale/VPN) and, from anywhere else, through a relay that passes sealed bytes it cannot read (on by default in builds that carry Nook's relay, see *Away from Home*), so the phone does not need to be on the same Wi-Fi as the Mac. It keeps a live connection while it is open (see *Staying Connected*).

The phone sees two kinds of sessions:

- **Sessions Nook runs (Workspace):** approve or deny, answer questions, send messages, and stop them. Under an
  approval, what you type denies it and tells the agent why (`decide` with `text`; the Mac passes it on the way the agent
  takes it, see *Deny with a Reason* in `docs/AGENTS.md`). An older Mac ignores the text and only denies.
- **Agents running in a terminal on your Mac** (through their hooks, e.g. Claude Code in Terminal or iTerm) and requests through Nook's workspace bridge: they appear in the list and send push notifications for approvals, questions, and finished or failed turns. Approvals can be denied, and low-risk ones allowed, from the phone or straight from the notification; questions and messages are answered in the terminal (`apps/macos/Services/Companion/CompanionAgents.swift`).

## Starting from the phone

The app is laid out as Nook's panel on the Mac: the Mac's three tabs, **Nook**, **Agents** and **Chats**, along the
bottom, with what waits for you as a count on each. Every tab starts with the same header (`PanelHeader`): Nook's orb on
the left opens the menu with the paired Macs, how the phone reaches the Mac, checking the connection, Live Activities
and unpairing (`MacMenu`; a small amber dot on the orb means the Mac cannot be reached), and the gear on the right pushes
**Settings** on that tab's own stack, as Settings opens from the Mac's footer. **Pull requests** push the same way from
the Agents header onto the Agents tab, as from the Mac's Agents footer (`TabRouter.pages`, `PanelPages`). Both have the
bar's Back button, what they open (a pull request) pushes on the same stack, and a tap on the tab goes back to its list.
On an iPad with room all five are sections of the sidebar.

The tabs move as every iOS app's do: each keeps where it was, a tap on the open tab goes back to its list from what you
opened there and, on its list, scrolls back to the top (`TabRouter.reselected`, `scrollsToTopOnReselect`). What you open
is pushed, so Back always leads where you came from: a session or chat from *For you* opens on the Nook tab itself
(`ChatRoute.session`, `.inboxChat`), a related session or a fork above the session you had open, and a notification
on the Agents tab with its list behind it. A list that comes back on screen (a tab switch, Back) shows what it kept and
does not ask the Mac for all of it again at once (`LoadPacer`). A chat in the Chats list swipes to the right to mark it
read or unread (a full swipe does it), and to the left as in Mail: *Archive* in its app where the app can (a full swipe
to the left archives at once), *Pin* in Nook, and *More*, a sheet half the screen high with everything the chat takes
(read in Nook or in the app, pin or mute in the app, open in the app, remove from Nook, delete), which closes after an
action and asks first before a chat goes (`InboxChatActionSheet`). A chat whose app cannot archive has no full swipe to
the left, so a swipe never opens the sheet by itself. Sessions swipe as the Mac's row buttons under the pointer
(`SessionSwipeRule`, `sessionSwipesLeft` on Android): to the left *Settle* (or *Reopen*; the full swipe, the Mac's
checkmark), *Pin* and *Snooze* (or wake), to the right *Mark as read* or *Mark as unread* (the full swipe, as a chat). A
session without those (an older Mac, an agent in a terminal) keeps *Archive* or *End* to the left. Pin and Snooze never
run from a full swipe; the rest is under a long press.

The **Nook** tab is the Mac's home, kept calm on a phone: the date and a greeting, **For you** (the sessions that wait
on you and the unread chats by name in one card, a tap away, `ForYouCard`), then one glance card with only the lines
that have something to say right now (the next meeting, what plays with play/pause, the agents at work, and a plan
limit once it runs past 80%; `HomeGlanceRow`), and Nook's conversations. The starters (the Mac's *Start with*) show
with Nook himself while there are no conversations, and after that as a row of chips above the box while you are in
it (`StarterStrip`). From a Mac without the home, what works, waits on you and is unread shows as one line of small
pills. The model, access and sources under Nook's composer, on the home and in a conversation, show only while you
write. A
session's header is the Mac's: *folder / title ⌄*, the title opening what you can do with the session (stop, snooze,
rename, archive…), with the agent and branch under it.

The **Nook** tab asks Nook something straight from its composer at the bottom (a new chat); the **Agents** tab's round
button opens the New session sheet. The quick actions on the app's icon start a session, ask Nook or open Chats. An
action the Mac does not allow this phone, or that the Mac is too old for, says why and what to change when tapped
(`QuickActionBlock`), so nothing you look for quietly disappears.

A chat in **Chats** you can only read says so at its end, with how to link its app in Nook › Settings › Chat apps to
answer it from the phone.

While a session Nook runs works, its composer offers **Steer now** (into the running turn, as the Mac's composer
steers) or **After this turn** (in line); the choice is remembered (`CompanionRequest.steer`, `SessionDigest.canSteer`,
`CompanionFeature.steer`). An approval or a question is docked right above the composer, in sight however far up you
read. The Agents list has search and a project filter, and touching and holding the app's icon offers New session, Ask
Nook, Answer a chat and the two sessions that need you most (`AppShortcut`).

**The whole conversation.** An agent's answer reads as blocks on the phone, as on the Mac: headings, lists, quotes and call-outs as type, and code and tables in a card that scrolls sideways (code can wrap and be copied); the parser is the Mac's `MarkdownBlock`. One entry travels cut at `CompanionConstants.lineLimit`; with a Mac that lists `fullTranscript` a cut entry says so (`TimelineEntry.clipped`) and *Read the whole message* asks for all of it (`CompanionOp.entry`, up to `TimelineEntry.fullLimit`). *Earlier messages* at the top asks for the page before the oldest entry the phone has (`timeline` with `item`), kept beside the live conversation so a live update never drops it.

**Reading holds still.** Every conversation on the phone (a session, a chat with Nook, a chat in your apps) reads in
one scroll view (`ConversationScroll`). It opens at the newest message and follows what arrives only while you are at
the end; once you scroll up it holds still however much the agent writes, and an arrow over the composer brings you
back. Only your own scrolling leaves the end, so a long answer arriving never counts as you scrolling away. What floats
over the end (a snoozed session's *Wake*, the arrow) is an overlay and never changes the conversation's room, the rows are a
plain stack (a lazy stack corrected its height guesses while you read), and the live step breathes in its opacity only.

**Live conversation.** With a current Mac, an open session no longer asks every few seconds: the phone says which
session is on screen (`CompanionOp.watch`), the Mac answers with its recent conversation and from then on sends only
what changed after the last entry both have alike, over the live connection (`TimelineDelta`, `timelineAfter`). A phone
that misses the entry an update builds on asks for the whole conversation once; after a reconnect the open session is
watched again. An older Mac keeps the asking.

**Review.** *Changes* in a session's header lists every file it changed in its folder, the most changed first, with its
lines added and removed and its patch (`CompanionOp.diff`, cut to fit one answer). Tap a line, and another for a range,
then *Comment*: the comment goes into the session's message as a `<review_comment>` with the lines quoted, the block the
Mac's review sends.

**Files and terminals.** With the right to operate, a session's menu opens its folder and its terminals, to read
(`CompanionOp.files`, `.terminals`). `CompanionWorkspace` decides on the Mac what goes: only inside the session's folder with
links followed, never `.git`, `.env` files or key files by their name, and at most 128 KB of a file. A name-based filter is
no guarantee, so give this right only to a phone you trust. Not for sessions on another machine.

**Previews.** A file that is no text (a picture, a PDF, a film, anything Quick Look opens) comes over from a Mac that lists
`filePreview` in pieces of 128 KB (`CompanionOp.fileData`, `FileChunk`; the phone puts them together in order with
`FileAssembly` and refuses a piece that does not follow, or a file that changed underway). The same rules as for reading
a file apply, and no file over 8 MB goes (the Mac refuses it, and the phone does not ask for one its folder lists as
larger). A picture shows right away; anything else opens in Quick Look (`FilePreviewViews.swift`), with *Share*. Only the
last preview is kept, in the app's temporary folder. The Mac logs the first piece of each as `companion_file_preview`.

**The dev server's page.** With the right to operate and a Mac that lists `preview` (`CompanionPreview.swift`,
`CompanionServer+Preview.swift`), a session's menu (and the iPad's inspector) has *Preview*: the page the agent is
building, opened on the phone as in Safari, with back, forward, reload and an address bar at the bottom
(`PreviewViews.swift`). `servers` lists the session's dev servers that serve a page (the same scan as the Mac's browser
bar, `DevServerScanner` and `DevServerProbe`); with more than one, the server button switches between them, and the
address bar takes a path or `localhost:<port>`. The phone never reaches the server itself: its web view asks for
`nook-preview://localhost:<port>/…`, each request travels sealed to the Mac as `preview`, and the Mac fetches it from
`127.0.0.1:<port>` and answers, a long answer in pieces of 128 KB (up to 16 MB, kept a minute for the phone to fetch,
`PreviewRests`). This works the same at home and through the relay. The rules (`PreviewPolicy`, tested in
`CompanionPreviewTests`): only a port a process in the session's folder listens on, never another port or host; only a
path on that server (no `//host`, no full address); `Host`, `Origin` and `Referer` as if the page were opened on the
Mac, the connection's own headers dropped both ways; redirects followed only on the same server; no session that runs
on another machine. Previews have a rate of their own (1200 requests a minute) and a replay log of their own in
`RequestGuard`, so a page's hundred requests never use up the budget of messages and approvals. The web view keeps no
data after it closes. The Mac logs each page (not every script) as `companion_preview`. Not yet: WebSockets (hot reload
does not reach the phone, *Reload* does), cookies across pages (each request carries the page's own), and pages that
link to `http://localhost` by full address instead of a path.

**Pictures and model.** The composer of a session and of a new session take up to two pictures (JPEGs made small
enough on the phone, `CompanionImage`); the Mac saves them where its composer keeps pictures and gives the agent their
paths below the words. A new session can pick its model from the Mac's composer menu for that agent; anything else
falls back to your default.

**Drafts.** What you type and do not send stays where you typed it, as the Mac keeps a draft per session: a session, a
chat with Nook (a new one too), a chat in your apps and the New session sheet each keep their own, also after the app was
closed, and it is gone once sent or cleared (`PhoneDrafts` in `apps/ios/Core/PhoneDrafts.swift`, at most 40, the oldest
first; unpairing clears them).

**One composer.** Every composer is the Mac's box: pictures, the camera and a file sit behind one **+** inside it. With the
turn's choices (a session, Nook) it is laid out as the Mac's: the text across the box on top, and one row under it with
the **+**, the choices (sideways when they do not fit) and the microphone and Send at its end; a chat keeps one line
(the **+**, the text, Send), as the phone's messaging apps. What waits in line (messages for after this turn, questions for
after Nook's answer) in a tray tucked against its top, as the Mac's composer shows its queue. A conversation (a session,
a chat with Nook, a chat) takes the whole height: the tabs step aside while you read and write and come back with the list.

**How a session ended.** When a session needs a next step, its conversation ends in a card as on the Mac: a usage limit
with when it resets, *Resume when it resets* and *Retry*; a failed turn with *Retry*; a settled session with *Reopen*
(`SessionEndCard`, only what `SessionDigest.actions` lists). While an approval or a question waits, *Stop session* sits
under its card, as the Mac keeps Stop beside it; a single question offers your own answer only where it takes one
(`SessionQuestion.allowsOther`), and a long ask (a plan) reads as blocks. The session's header menu has *Copy ›
Conversation* and *Share as Markdown*, the Mac's export (`SessionExport`) from what the phone has
(`SessionMarkdown` in `apps/ios/Core`).

**The queue, as on the Mac.** Each message waiting for the end of the turn has the Mac queue tray's actions, where the
Mac lists them for the session: *Send now* (the arrow: it steers the running turn, or starts the next one), and in its
menu *Edit*, *Move up*/*Move down* and *Remove from the queue* (`SessionAction.editQueued`, `moveQueued`,
`sendQueuedNow` with the message's id in `items`, `unqueue`). Edit is offered while no edit of the line runs on the Mac.

**What comes next.** After a finished turn the Mac's suggested next message (`SessionDigest.nextPrompt`, the grey
suggestion of its composer; the Mac writes one while a phone has the session open, as its own composer asks) sits in the
tray over the box: a tap puts it in the field to read first, the cross hides it. What Nook could do next for what was just
said (an agent on a side task, a reminder, an event; the Mac's `ActionSuggestionBar`) shows above the composer of a
session, a chat with Nook and a chat of your apps alike (`SessionDigest.suggestion`, `ChatDigest.suggestion`,
`InboxChatDigest.suggestion`, `CompanionFeature.actionSuggestions`, `CompanionSuggestions.swift`): its steps and why,
*Do it* and the cross (`suggestionAct`, needs *operate*; the steps run through the Mac's `runDraftActions`, so anything
risky still asks there; logged as `companion_suggestion_run` and `companion_suggestion_dismiss`). The Mac looks while
a phone has the conversation open, with its own gate and pace.

**Lineage.** A session's related sessions travel with it (`SessionDigest.lineage`, `LineageDigest`, from the Mac's
`LineageGroups`): its parent, the forks and comparisons made from it, the tasks it delegated and its side chats. The
header menu has *Lineage* (with "· 2 running" while tasks work) listing them with their role and state, ended tasks under
*Previous agents*; the delegated tasks and side chats that still work or wait show in a strip above the composer, as the
Mac's sub-thread strip. A tap opens that session; one the live list leaves out is asked for by its id first (`history`
with `items`).

**Nook's composer choices.** With a Mac that lists `nookComposer`, Nook's box on the home and in a chat has the Mac's row
under it: the model Nook thinks with (by agent and on the Mac), what Nook may do by itself (`NookAccess`) and the sources
it reads (automatic, only these, never use), each a quiet pill (`NookComposerDigest`, `CompanionNookComposer.swift`,
`nookComposer` and `nookComposerSet`). The sources are the open chat's own (a new chat's become the next one's, as on the
Mac). Changes need *operate* besides the Nook chat scope, are checked against what the Mac offers, and are logged as
`companion_nook_composer`; Nook's widest access (`NookAccess.more`, which may take over the Mac's mouse and keyboard) is
chosen on the Mac by default, or from the phone when the paired device has the opt-in `fullControl` scope enabled.

**Find and changes in a conversation.** *Find in conversation* in a session's header menu opens a bar over the
conversation that finds words in your messages and the agent's answers ("2 of 5", previous and next), lighting the match
and bringing it in sight. Under a turn's last answer, the files it changed fold into one card ("3 files changed +12 −4",
`PhoneTurnChanges` in `apps/ios/Core`), each file opening to its patch, as the Mac's card under a turn.

**Nothing lost.** A message the Mac refuses stays in the session with why (*Not sent*), to edit and send again with its
pictures, or to discard.

A notification that an agent's turn finished, failed or hit a limit has a **Reply** field: what you type goes to that
session as a message (through the outbox), without opening the app.

## Pairing

1. **On your computer:** on a Mac, go to **Settings › iPhone**, enable **iPhone Companion**, and click **Pair an iPhone**. On Windows or Linux, go to **Settings › Companion**, turn on **Companion on your phone**, and click **Pair a phone**. Nook displays a one-time QR code (and a `nook://pair?…` link) valid for 5 minutes.
2. **On your phone:** Open **Nook Companion** (iPhone) or Nook › Companion (Android) and scan the QR code (or paste the pairing link). The pairing screen names both places, so the same steps work for a Mac and a PC. The iPhone app registers the `nook://` scheme, so scanning the code with the Camera app opens it too.
3. The first authenticated request proves the phone holds the shared key; the computer stores the paired device key (the macOS Keychain on a Mac, the system's secret store on Windows and Linux). Unpairing deletes the key on either side. When the computer removes a phone that is connected live, it tells it first (see *When the Mac is out of reach*), so the phone says *Pair again* instead of looking for it.

## Several computers

One phone can pair with up to eight computers: Macs, and PCs running Nook for Windows or Linux, side by side (`CompanionPairings`, `packages/protocol/Sources/CompanionPairings.swift`, tested in `CompanionPairingsTests`; on Android `core/src/companion/client.rs`). *Pair another computer* is in the menu under Nook's orb and in the quick switcher.

- **What kind of computer:** `hello`, `list` and `subscribe` answers carry `platform` (`"macos"`, `"windows"` or `"linux"`; `CompanionPlatform`). The phone keeps it with the pairing (`PairedMac.platform`; `Pairing::platform` on Android) and shows a laptop for a Mac and a monitor for a PC. An older Mac sends no `platform` and is treated as a Mac. Where the computer's name is not known yet, the phone says "your Mac" for a Mac and "your computer" for a PC.
- **The quick switcher:** with more than one computer paired, the line under the tab title ("Studio · live") is a button. A tap lists every paired computer with its icon, its name, whether it is live (the active one) or online/offline at the last check (the others), and how many sessions wait on you there, plus *Check the connection* and *Pair another computer*. The orb's menu starts with the same list (`ComputerChoices` on the iPhone, `computerChoices` in `src/lib/companion.ts` on Android), and Settings lists the others with the same status line.
- **One active computer:** the live connection, the tabs and the Live Activities follow the active computer; picking another one moves the connection there. *Unpair from this computer* removes only the active one.
- **The others in the Agents list:** every other computer is asked for its sessions when the phone connects and every 30 seconds (one short `list` over its own routes), and its sessions show under *On <name>*, what waits on you first. The same check fills the switcher's online/offline state and counts. A tap makes that computer active and opens the session.
- **Kept per computer:** each one has its own key, routes, features, platform and outbox (`companion-outbox-<id>.json`), keyed by the id of its pairing key, so a message written to one computer never goes to another. The Mac a phone was paired with before this keeps its old storage names; the single stored pairing is turned into the list on the first launch (`PairingStore`).
- Push notifications and Live Activities come from the computer they belong to, and a button on a notification goes back to that computer (the push names it, see *When the Mac is out of reach*), also when another one is active. A notification from a computer that does not name itself goes to the active one.

## What the App Does

- **Agents tab:** every session on the Mac, read top-down as what happens and what is left to do: the sessions at work first (*Working*, each with a pulsing dot and how long ago it last moved), then what waits on you (*Waiting on you*, with its count, never folded), then the rest; with neither working nor waiting, one calm line says so. A session at work stays on top also when it is pinned, settled or snoozed (`SessionShelf.onPhone`, `phoneShelf` in the Tauri/Android companion). As in the Mac's Agents list, the search and a view menu sit on one row above the list; with *Group by project* on (the default, remembered on the phone) the rest reads under each project, newest project first, grouped as the Mac's list groups it (`SessionDigest.project`: an agent's own worktree under the repository it was made from; an older Mac sends none, and the session's folder stands in), each folder folding away (remembered) and its **+** opening New session on that project (when the Mac offers it among the folders a session can start in, `ProjectGroups` in `apps/ios/Core/AgentsLayout.swift`); with it off, the eight most recent show under *Recent* (*Show more* for the rest). Touching and holding a row offers *Send a message* (the session opens with the keyboard in its composer), *Stop* (after a confirmation, for a session Nook runs that works or waits) and *New session here*, beside snooze, archive and end. What a new session can start with is asked once per connection, so the New session sheet opens on it at once; a session that was just started opens straight away and is asked for until the Mac lists it. An approval or a question you answer leaves every list at the tap, before the Mac confirms it (`SettledItems`): for 15 seconds a list from the Mac that still holds it does not bring it back, and it shows again only when the Mac could not take the answer. A row is the Mac's sidebar row (`AgentRowLayout`, shared with the Mac): the folder with the state or how long ago on the right, the session's name, and the branch with the lines it changed (`SessionDigest.linesAdded`, `linesRemoved`, from the Mac's list) and the agent's logo at its end. Rows are drawn again only when their session changed or their age moved on a minute (`AgentRow`, `.equatable()`), not each time the list redraws while an agent streams. The live list holds the newest 25 sessions (`CompanionHistory.liveCount`); with a Mac that lists `history`, *Show older sessions* below them pages in the settled ones, 25 at a time and newest first, under *Older* (`CompanionOp.history`; a page ends at a cursor of the last session's time and id, so a session that moves to the top in between shifts no page), and the search also asks the Mac, a moment after you stop typing, for every session that matches all the words in its title, folder, branch or agent, the older ones listed under *Older matches* (*More matches* for the next page). An older session opens like any other; one you write to moves back into the live list. A session opens as a conversation: your messages, the agent's replies, the tools it ran and the files it changed, what waits on you (approve, deny, answer), and a field to send the next message. **Stop** ends a running session.
- **Agents tab, as on the Mac:** with a Mac that lists `agentsTab` (`packages/protocol/Sources/CompanionSessions.swift`, `CompanionServer+Sessions.swift`) the phone's Agents tab does what the Mac's does, for every coding agent Nook runs the same way (Claude Code, Codex, Gemini CLI, Cursor, OpenCode, Antigravity, Grok, the ACP agents): the Mac lists per session what applies now (`SessionDigest.actions`) and checks it again for every request. The list is the Mac's sidebar: the Mac sends each session's place in its own Agents list (`SessionDigest.place`, `SessionListPlace`: section, order, sub-thread depth, and whether it groups by project, worked out with `InboxLayout.sections` from your pins, order, *Show working* and *Group by project*), and the phone lays it out so what works and what is done never run into each other, each part under its own header: *Working* first (every session at work that needs nothing from you, also a pinned one and one the Mac keeps in Active while its *Show working* is off), *Waiting on you* (answered right there), *Pinned*, *Done* (the rest of the Mac's Active: finished and not settled yet, under its projects only when the Mac groups by project), then *Snoozed* and *Settled* (`MacListLanes`). Every row under *Done* settles with its own check at the row's end, the Mac's checkmark under the pointer, and *Settle all* settles the whole shelf. An older Mac sends no places; the phone then shelves the sessions itself (*Working* and *Waiting on you* on top, *Pinned*, the rest, *Snoozed*, *Settled*; `SessionShelf`). Touch and hold a session for the Mac's row menu in its order (`SessionMenu.row`): rename, pin, settle or reopen, snooze, fork (the fork opens), restart the agent, mark as unread, main thread, *Copy* (path, branch, session id), archive and delete (with *Delete with worktree* where the session's own worktree is unused and the Mac's cleanup rule does not already remove it; Git keeps a worktree with uncommitted changes). The session's header menu has the Mac's header order (`SessionMenu.header`): stop, retry, settle, rename, regenerate title, fork, restart, pin, snooze, mark unread, copy, archive, delete. An approval the agent can remember has *Always allow* (`CompanionRequest.decision` "always", only for what the phone may allow at all). A question with several parts or several answers is answered on the phone one part at a time with *Back*/*Next* and checks (`SessionDigest.Item.questions`, `CompanionRequest.answers`, checked by `SessionAnswers`). The composer's row is the Mac's: the model pill (the agent's logo, the model, the effort as a dimmer word, marked while the session works as a main thread) opens the Mac's model picker as one sheet with the model, the reasoning effort, the mode, and at its foot the access (never above *allow edits* from a phone; read only in Plan) and the main thread, and a *Plan* pill beside it while the session plans turns Plan off (`SessionDigest.controls`, `setModel`, `setEffort`, `setMode`, `setAccess`, `mainThreadOn`/`Off`; another agent or account is switched on the Mac). The tray above the box is the Mac's too: the pull requests the session works on (`pulls` with `session`: its own branch's right above the box, the others above it with the open ones nearest, more than three folded behind one row; a tap opens the pull request). On the phone the tray never takes the room the conversation needs: with live tasks and pull requests together taking more than two rows beside the queue (three without it), they fold into one line ("2 tasks · 2 pull requests", amber *Waiting on you* when a task asks something) that opens them (`TrayFold`), then the messages waiting for the end of the turn, each with a way out (`queued`, `unqueue`). *New session* adds a name, the effort and the access (never above *allow edits*, as before; plan mode always takes the safest), the base branch of a new worktree, and a file (`LaunchRequest.effort`, `permission`, `baseBranch`, `attachments`). An older Mac shows the phone's earlier Agents tab. Not on the phone (yet): merge back, edit from here and revert, typing into the agent's terminal, editing files, the inspector, guest links, the command palette, several sessions selected at once, moving pinned sessions up or down, the per-session auto-settle opt-out, and switching a session to another agent or account. Sessions of agents running in a terminal on the Mac (through hooks) get *Always allow* and *End*, but not the list menus, which need a session Nook runs.
- **Done since you last looked:** the Mac sends a finished session that you have not opened since as `attention` "ready", from the same visits as its own list (`SessionVisits`, `CompanionServer.unseen`), for sessions Nook runs and agents in a terminal alike. Opening a session on the phone (`watch`) counts as a visit, also for the one the phone leaves and when the phone comes back in front with it open, so it clears on the Mac too, and one opened on the Mac clears on the phone (the list is pushed again when the visits change). A session open on a phone in front never reads as done, as the one open on the Mac never does; a settled one never does. *Mark as read* (`SessionAction.markRead`, listed instead of *Mark as unread* while a session reads as done) marks it seen without opening it. In the Mac's own list (a Mac that sends places) such a session stays in its place with the green *Ready* label and a bold title, as on the Mac; for a Mac that sends no places the phone shelves it under *Done* after *Waiting on you*, with *Settle all* (`SessionShelf.done`). A row swipes as the Mac's row buttons: to the left *Settle* (the full swipe), *Pin* and *Snooze*, to the right read or unread, as a chat (`SessionSwipeRule`, `sessionSwipesLeft` in the Tauri/Android companion); archive is in the row menu.
- **New session (`+`):** type a task, pick a connected agent and one of the folders you recently worked in on the Mac, and optionally *plan first*, start it as a *main thread* (the agent hands its work to sub-threads that report back; `LaunchRequest.mainThread`, offered for an agent the Mac lists with `canMainThread`) or work *on its own branch (worktree)*. Account, model, and effort come from the Mac's remembered choices for that agent.
- **Prompt links:** a `nook://prompt?text=…&project=…&agent=…` link (the same links the Mac opens; the Mac also reads `repo=owner/name` to pick the project with that GitHub remote, and `pr=owner/name/123` to open the session linked to that pull request or, after you confirm, a new worktree on its branch) opens *New session* with the task filled in and the named folder and agent picked when the Mac offers them. It never starts by itself: you read the task and tap Start. Links are parsed by the shared `PromptLink` (`packages/protocol`), which strips hidden characters and refuses overlong text.
- **Quiet for what you are looking at:** a push about the session open on screen arrives without a banner or sound; the session's screen already shows what changed.
- **The Mac's rules for pushes too:** the quiet hours are the Mac's (Settings › Notifications, `NoticeRules.quietHours`; hours set for the phone before carry over once), and an agent switched off there, or a session you snoozed or marked finished, sends no "finished" or "failed" push. Approvals and questions always go (`NoticeRules.allowsAgentPush`).
- **Chats tab:** the Mac's Chats tab: WhatsApp (through the phone linked to Nook) and every other chat app Nook collects on the Mac (Telegram, Messages, Slack…) in one list, newest first, with a search and *All / Unread* once there are more than eight, and a badge for what is unread. A chat opens as bubbles (quotes, reactions, ticks, files by name). A WhatsApp chat can be answered from the phone, also as a reply to one of its messages (long-press it): your own words and your own tap, sent and logged as in the Chats tab on the Mac. Any other chat is read-only on the phone and answered in its own app; *@nook* drafting stays on the Mac. Opening a chat reads it in Nook the way opening it on the Mac does (Settings › Chat apps); *Mark as read* in a chat's menu passes that on to the chat's app where Nook can tell it (WhatsApp, Telegram, an app Nook's chat helper links), and *Mark as unread* is Nook's alone.
- **Nook tab, as on the Mac:** with a Mac that lists `nookChats` (`packages/protocol/Sources/CompanionNookChats.swift`, `CompanionServer+NookChats.swift`) the phone's Nook tab does what the Mac's does. The home asks for the Mac's own home (`home`, on appear, on pull to refresh and every minute while it shows): the greeting counts the Mac's *For you* rows, which replace the phone's own (a row names the session or chat it is about, `HomeDigest.Line.session` and `chat`, and a tap opens that one on the Nook tab, Back leading home; from an older Mac an agent's row opens Agents), the Mac's glance (`HomeGlanceGrid`) is one card of rows that each show only when they have news: the next meeting with how soon (a tap starts a chat that prepares you for it), what plays with play/pause (`music`, only with the `music` scope; the same on Android), the agents at work (a tap opens Agents; the ones that wait on you are in *For you*), and the fullest plan limit once it passes 80% (opens Settings); a Nook update that waits for a decision stays a card of its own above it. The Mac's starters (`HomeDigest.suggestions`) replace the fixed ones, with Nook himself while there are no conversations yet and as chips above the box while you are in it. The conversations are in the Mac's order (`NookChatSections`, from `ChatDigest.pinned`, `archived`, `unread`, `created`, `scheduled`): what asks for you on a card of its own (Nook writing, a plan or draft waiting, an unread answer), then the pinned ones and the rest by age as one list under one header (each row says when, with a one-line preview), the six most recent first and *Show all* for the rest, with a search over the open list (from seven conversations) (the Mac sends it whole, and the same words find the same) and the archive at the foot (`chatSearch` with `allow`, searchable; `conversationsArchived` counts it). Touch and hold a conversation, or use the "…" in its header, for the Mac's conversation menu (`chatAct`, `NookChatAction`): rename, pin or unpin, mark as read or unread, *Copy conversation* (Markdown as the Mac's `ChatExport` writes it, from the messages the phone has), *Retry last answer* (in the conversation), archive or unarchive, and delete (asks first); archive, delete and retry wait until Nook finished its answer, as on the Mac. A question asked while Nook still answers waits in line as on the Mac (`AppModel.handleUserText`, `NookChat.enqueue`) instead of stopping the answer, for every phone, and shows dimmed under the answer (`ChatDigest.queued`); pictures go with a question (`ask` with `images`, at most two, as the Mac's composer adds them; a picture alone asks what is on it). The Tauri/Android companion does the same in `HomeTab.svelte`, `NookChat.svelte` and `nook-chats.ts`. An older Mac shows the earlier Nook tab. With `actionCards` (`ChatPlanCard`, `ChatMailCard`, `CompanionOp.chatConfirm`), proposed action plans and mail drafts render interactively right in the phone's Nook chat so you can inspect steps, approve & run or cancel a plan, and send or dismiss a mail draft directly (requiring `approve` + `fullControl`; without `fullControl`, cards show a hint pointing to Settings › Devices). Charts and interactive HTML pages still say *see it on your Mac*. Not on the phone (yet): the hover cards, several conversations selected at once, editing or reordering the questions in line. New scheduled tasks and their finer settings are made by asking Nook or in the Mac's editor (see *Scheduled tasks* below).
- **Chats tab, as on the Mac:** with a Mac that lists `chatActions` (`packages/protocol/Sources/CompanionChats.swift`, `CompanionServer+ChatActions.swift`) the phone's Chats tab does what the Mac's does, for every chat app the same way and only where the chat's app takes it: the Mac lists per chat what it takes (`InboxChatDigest.abilities`, from `ChatAbilities`), and checks it again for every action (`runInChat`). The list has the Mac's views (*All*, *New*, *Only in Nook*, *Read*), one app at a time with its *Chats*, *Status* and *Channels* (`inbox` with `allow`), the chats you pinned on top and the rest by day (*Today*, *Yesterday*, *This week*, *This month*, *Earlier*, folding), *Mark all as read*, and a search through every message (`inboxSearch`, the Mac's `ChatsEntry.found`). Touch and hold a chat (or its "…" menu, or its info) for read in Nook or in its app, unread, pin in Nook, pin and mute in its app, archive, remove from Nook and delete in its app (the last two ask first). In a chat: emoji (the Mac's six quick ones and more; a tap on an emoji under a message takes yours back or adds it), reply, copy, edit your message, forward to up to ten chats, delete for you or for everyone, message info, votes on polls, photos, video frames, GIFs and stickers in the bubble (`inboxMedia`, 720 px JPEGs of at most 64 KB, three per request, kept in the caches folder by version, `ChatMediaStore`) to enlarge and share, *Edited* and deleted messages and group notices as on the Mac, older messages at the top (`inboxOlder`, read back from the chat's app where Nook has no more; `InboxPaging` keeps them when new ones arrive), pictures from the library or the camera and a file with your words (`inboxSend` with `images` and `attachments`, within the limits of a message), and the chat's info (`inboxInfo`: description or bio, details, people and admins) with *Call* through the phone itself where its app gives a number, and *Open in* the chat's app on the phone. A chat Nook can only read offers *Open in* its app. Not on the phone yet: voice messages, sending polls, places, contacts, stickers and GIFs, a message's edit history, calling through the app on the Mac, and *@nook* drafting, which stays on the Mac.
- **Chat pictures:** with a Mac that lists `avatars`, every chat in the list names the version of its picture (`InboxChatDigest.avatar`, a hash of the file and when it changed), and the phone asks for the pictures it does not have yet with `avatars` (up to 8 chats per request, `ChatAvatar`: 120 px square JPEGs of at most 16 KB, made from the same file the Mac's Chats tab shows; `CompanionAvatars`). It keeps them in its caches folder (`ChatPictures`) and asks again only when a version changes; a chat without a picture shows its initials, as before.
- **Nook tab:** Nook's own conversations (the same ones as in the notch), with the box to ask him something at the bottom. Ask a question in a new chat or continue one; the answer streams in. It runs through the same brain pipeline as on the Mac; plans, mail drafts, and charts in an answer are shown and approved on the Mac. A question from the phone does not open the notch.
- **Pull requests:** *Pull requests* in the Agents header (and in a session's menu, for the ones linked to it) lists what the Mac's Pull requests page lists: yours, for your review, watched. A pull request opens with its summary, checks and files, and each file's patch on the phone: tap lines to comment on them (a range ends on the last line you pick), mark files viewed (they say when they changed since), then send one review: comment, approve or request changes (`pullAct`). *Merge* offers the methods the forge allows. A pull request the Mac does not send says so, with *Try again* and *Open in browser*, instead of loading for ever. The Mac reads and acts with its own accounts and keeps the rules of its own page: a verdict or merge goes only at the head the phone saw, a merge only when the quick merge would allow it (`PullRequestQuickRunner.blocker`: not a draft, no conflict, no failing checks, rights on the repository), it needs the *operate* scope, and each is the phone's own tap, logged. *Work on this* (`pullWork`) starts a session on the Mac in a worktree on the pull request's branch, with the Mac's normal approval rules. The last list and each pull request opened are kept on the phone (`PullCache`) and read as "as of" without a connection; acting needs the Mac. Code: `CompanionPullRequests.swift`, `CompanionServer+PullRequests.swift`, `PullRequestViews.swift`, `PatchPositions.swift`.
- **Issues:** with a Mac that lists `issues`, an *Issues* row above the pull requests opens the list the Mac shows under Agents › Issues: the issues assigned to you, mentioning you or written by you from every forge and tracker the Mac reads (GitHub, GitLab, Gitea/Forgejo, Linear, Jira), with chips for your part in them, a search and closed ones on request, grouped by repository or project. A tap opens the issue in the browser; a session for it starts on the Mac (Start session). Read-only, *read* scope; the Mac reads with its own tokens. Code: `CompanionIssues.swift`, `CompanionServer+Issues.swift`, `IssueViews.swift`. The Tauri/Android companion does not show it yet (WINDOWS-PARITY AG-160).
- **Pull requests, as on the Mac:** with a Mac that lists `pullActions` (`PullList`, `PullActionRules` in `CompanionPullRequests.swift`) the page is the Mac's Agents › Pull requests sized for a phone, on the iPhone (`PullRequestViews.swift`, `PullRequestParts.swift`) and the Tauri/Android companion (`PullRequests.svelte`, `lib/companion-pulls.ts`). Over the list: the Mac's attention chips with counts (*Review*, *Failing*, *Ready to merge*; a search narrows the counts), the search with the Mac's qualifiers (`label:` with `label:a,b` and `-label:`, `repo:`/`-repo:`, `author:`, `branch:`, `draft:`, `review:`, `checks:`, a bare scoped label such as `area:ui`), and one menu for the state (open with drafts, closed, merged, all), the Mac's seven orders (`PullRequestSort`) and the grouping (involvement: for your review, yours, watched, linked; or by repository), kept across launches. A row shows the review decision, up to three labels with their colors, when it was opened, its checks passed of all ("28/30") and its comments (`PullDigest.labels`, `created`, `comments`, `checksPassed`, `checksTotal`). Touch and hold a row for *Copy link*, *Open in browser* and the Mac's quick actions (merge and close an open one, *Ready for review* and close for a draft, reopen a closed one), each asked first and sent only after the pull request was read again. One pull request has *Summary*, *Conversation*, *Checks* and *Files* as chips; the Summary shows the Mac's side info (reviewers asked, assignees, labels, milestone, the issues it closes, auto-merge and who turned it on, a branch behind its base with *Update branch*). *Conversation* has the comments and reviews with words, then each thread on a line with its replies, *Reply*, *Resolve*/*Unresolve* (resolved ones folded), and *Add a comment* at the end. The "…" menu has the Mac's action menu for what applies now: copy and open the link, refresh, *Ready for review*/*Convert to draft*, *Update branch*, *Rebase branch*, auto-merge on (per method) or off, *Rerun failed checks* (also on the Checks tab), reopen, and *Delete branch* and *Close*, which ask first; *Merge* also offers auto-merge when the forge would merge by itself later. The Mac lists what the pull request takes now by the same rules as its menu (`PullDetailDigest.actions`, `PullActionRules.allowed`), checks it again for every request (`notAllowedFromPhone` otherwise), takes the branch actions only at the head the phone saw, and logs each one (`companion_pr_<kind>`: `companion_pr_close`, `companion_pr_reopen`, `companion_pr_ready`, `companion_pr_draft`, `companion_pr_autoMergeOn`, `companion_pr_autoMergeOff`, `companion_pr_updateBranch`, `companion_pr_rebaseBranch`, `companion_pr_rerunFailed`, `companion_pr_deleteBranch`, `companion_pr_note`, `companion_pr_reply`, `companion_pr_resolve`, `companion_pr_unresolve`, beside the forge action's own entry). Every forge Nook reads gets the same, where it takes it (`PullRequestForgeFeatures`); *Rerun failed checks* is GitHub only (it reruns the failed jobs of GitHub Actions runs, `WorkflowRunAction.rerunFailed`). An older Mac shows the earlier page. Not on the phone (yet): the Actions run browser and dispatching a workflow, several pull requests selected at once, the pull request tabs, the review guide, focus and timeline views, editing the title or description, requesting reviewers and editing labels, admin merge and merging a stack, revert, and maintainers' edits.
- **Settings on the phone:** with a Mac that lists `notifySettings` (`CompanionNotifySettings` in `CompanionPush.swift`, `CompanionServer+NotifySettings.swift`) Settings has a *Notifications* group like the Mac's Settings › Devices › Notifications: notifications on or off, which kinds (approvals, questions, finished, failed, usage limit reached), *Only when you are away from the Mac*, *Show session titles*, and the quiet hours (from, until, let approvals and questions through), which the Mac keeps with its own notices (`NoticeRules.quietHours`). They hold for every paired phone, as on the Mac. Reading them needs *read* (`notifySettings`), changing them *operate* (`notifySet`), checked again by the Mac and logged as `companion_notify_settings` with what changed; without *operate* the rows show but cannot change. *What this iPhone may do* lists the phone's scopes as the Mac granted them, to read only (they are changed on the Mac, Settings › Devices). Appearance and language are not on the phone: it follows iOS (or Android).
- **Dictation:** a microphone button next to Send in every composer. It listens with `SFSpeechRecognizer` in your languages (the phone's preferred ones the recognizer supports; a menu on the button picks one), on the iPhone itself (`requiresOnDeviceRecognition`) wherever the language supports it; the menu says when a language is heard by Apple's service instead. The text lands in the field to read before you send it; no audio ever goes to the Mac (it would not fit the sealed channel cheaply, so there is no *transcribe on the Mac* route). Needs the microphone and speech recognition permissions.
- **Share to Nook:** the share sheet's *Nook* takes text, a link, up to two pictures or one file (at most 150 KB, `CompanionFeature.attachments`) into a new session, an existing one, or a question to Nook (words only). The extension holds no pairing key: it leaves the share in the app group (`ShareQueue`), the app picks it up the next time it opens and sends it through its outbox, where it waits while the Mac is away (and says so when it waited too long, or the queue is full). Targets (folders, agents, recent sessions) come from the app group's last list of the Mac. Needs the App Group on the app id `nl.imdigital.nook.companion.share`.
- **Agent activity widget:** a widget for the Home Screen (small and medium) and the Lock Screen (rectangular, circular and inline) that shows the same agents as the Live Activity: the sessions that work or wait on you, waiting ones first, at most five (`AgentActivitySnapshot` in the app group, written by the app from every list it takes in, from the same `LiveActivitySnapshot` the Live Activity uses). It refreshes when the app takes in a new list (a changed list, or one ten minutes newer); unfinished work it shows reads as *Out of date* ten minutes after the app last heard from the Mac, as a Live Activity's stale date does, since a closed app hears nothing. A row opens its session; unpairing clears it.
- **Usage widget and quick actions:** the Home Screen widget (*Plan limits*, small and medium) shows each agent account's limits and when they reset, from what the Mac last told the app (`UsageSnapshot` in the app group, refreshed while the app is open, at most every ten minutes). Its timeline has an entry at every reset (`UsageWidgetTimeline`), so a limit reads "reset" on time without the app or the Mac; numbers older than a few hours say how old they are. Touch and hold the app icon for *New session*, *Ask Nook*, *Answer a chat* and the sessions that need you.
- **Diagrams and math:** a message with a Mermaid fence or math (`$…$`, `$$…$$`, a `math` fence) draws like on the Mac, from the same bundled `mermaid` and `katex` files (no network; the page's policy allows none). Touch and hold a diagram to save it to Photos (add-only permission).
- **Snooze:** besides an hour, this evening and tomorrow morning, *Pick a time…* snoozes to any moment up to a month ahead (`snoozeUntil`) and *Until the limit resets* to when the usage limit that stopped the session resets (`snoozeLimitReset`, offered while the Mac knows that moment, `SessionDigest.limitResetsAt`).
- **Main thread:** a session's menu turns its main thread on or off (`mainThreadOn` / `mainThreadOff` in `SessionDigest.actions`), as the Mac composer's switch does; the Mac lists the one that applies, only for an agent that may delegate. A phone that predates them leaves the two names out.
- **Commit, push and pull request:** with a Mac that lists `gitQuick` (`packages/protocol/Sources/CompanionGit.swift`, `CompanionServer+Git.swift`) a session that is not working shows the Mac's commit row under its conversation and at the top of its changes (`GitStepCard`): the one step its branch needs (commit, commit and push, a pull request, pull), in the Mac's words, with the other way to go beside it (a new branch and pull request of their own) and a line on where the work goes. The step runs on the Mac through the same resolver and workspace as its button (`GitQuickResolver`, `performQuickGit`), so the agent writes the commit message and the pull request there; `git` reads the state, `gitAct` starts a step and answers at once with the step under way, and the phone looks again every two seconds until it ends, then shows how it went with *View PR* for the pull request it opened. Pushing to the default branch asks first on the phone and on the Mac (`allow`). It works for sessions Nook runs and agents in a terminal alike (through their folder), never for a session that works or one on another machine. Needs *operate*.
- **Scheduled tasks:** with a Mac that lists `scheduledTasks` (`packages/protocol/Sources/CompanionTasks.swift`, `CompanionServer+Tasks.swift`) the Nook tab has one quiet *Scheduled* row with how many there are and what runs next; it opens every task of the Mac, Nook's and the agents', in the Mac's order: what runs first, then *Paused and done* (`ScheduledTaskOrder`). A tap opens the latest run (Nook's conversation, or the session it writes to); a long press runs it now, pauses or resumes it, or deletes it (`taskAct`, with the result the Mac's Run now gives: started, busy, or scheduled tasks switched off). A new task is asked of Nook in words (*Ask Nook for a new task* opens a chat that starts with it), which has the tools to plan one; the Mac's editor stays the place for webhooks, filters and access.
- **Model:** the session composer has the Mac composer's model menu for the session's agent (`model` in `SessionDigest.actions`, `text`: a `LaunchOptions.Model` id, "" for the agent's default). The Mac switches it as its own menu does (`applySelection`): from the next turn, in the same conversation. `SessionDigest.agentID` and `modelChoice` tell the phone which agent's models to offer and which one is chosen; a Mac only takes a model its menu offers.

Which of these the phone offers depends on the Mac: the `hello`/`list` answer lists the `features` it understands (`start`, `timeline`, `chat`, `home`, `usage`, `music`, `inbox`, `liveActivity`, `manage`, `stream`, `routes`, `retry`, `relay`, `requestUpdate`, `installUpdate`, `steer`, `liveTimeline`, `diff`, `images`, `clock`, `revoke`, `foreground`, `resume`, `pullRequests`, `attachments`, `gitQuick`, `scheduledTasks`, `history`, `compression`, `filePreview`, `liveChats`, `avatars`, `fullTranscript`, `appIcons`, `liveConversation`, `deviceKey`, `chatActions`, `nookChats`, `nookComposer`, `actionSuggestions`). A Mac (or the Tauri app) without them keeps working with the approve/answer/send/stop features only. The Tauri app lists `deviceKey` alone.

## iPad

The same app runs on an iPad (`TARGETED_DEVICE_FAMILY` 1,2), in every orientation and next to other apps. The iPhone's
layout does not change.

- **Split view:** at a regular width (`horizontalSizeClass == .regular`) the tabs become one `NavigationSplitView`
  (`CompanionSplitView` in `SplitViews.swift`): the chosen section's list on the left (Nook's chats, Agents, Chats, Pull
  requests or Settings, with the sections in a bar under it) and what you opened on the right. The lists and screens are
  the phone's own; only where a row opens differs (`OpenLink`: a navigation link on the phone, the detail column on the
  iPad), and the open row is lit (`detailSelected`). Both layouts share the same paths, so what you had open stays open
  when the window gets narrow (Slide Over, a small Split View, Stage Manager) and the phone's tabs take over.
- **Workspace beside the session:** a session's Files, Terminals and Pull requests open in an inspector next to the
  conversation (`SessionWorkspaceMenu`, `WorkspaceInspector`), so you read the files while you follow the agent (where
  the conversation would get too narrow, as in portrait, the list folds away while the inspector is open); at a compact
  width they push, as on the phone. Conversations and composers keep a reading width (`readingColumn`).
- **Keyboard:** with a hardware keyboard, ⌘N starts a new session, ⌘[ and ⌘] open the session above or below in the
  Agents list, ⌘F shows and focuses the search of the list on screen, ⌘K finds a session, ⌘1… switches section, and
  ⌘↩ sends from the composer you type in (`CompanionMenuCommands`; hold ⌘ to see them). The pointer lights rows and
  buttons as the Mac's hover does.
- **Drag and drop:** pictures, a file, links and text dragged onto a session, the New session sheet or Nook's chat wait
  in its composer to read first (`composerDrop` in `ComposerDrop.swift`); nothing is sent by dropping. Pictures follow the
  photo picker's rules (`CompanionImage.maxCount`, needs `images`), one file of at most 150 KB goes with a session's
  message as from the share sheet (`CompanionFile`, needs `attachments`), and Nook's chat takes words only. What does
  not fit is named in a notice.

## Android

Nook for Android (`apps/tauri`, see [`TAURI.md`](TAURI.md)) is the same companion as the iPhone app, laid out and
worded the same. Not in it yet (the iPhone has them): drafts kept per conversation, the session's end card, the queue's
edit, move and send now, the suggested next message, what Nook could do next, lineage, Nook's composer choices, find in a
conversation and the changed-files card per turn (`ANDROID-COMPANION-TODO.md`). Once a phone is paired, the companion is the whole Android app (`companion-shell.svelte.ts`); Nook on
the phone itself (its own brain) is in Settings › *Nook on this phone*, and is the app again while nothing is paired.

- **Look:** the iPhone's screens rebuilt in `apps/tauri/src/views/companion` from its SwiftUI views: the tabs Nook,
  Agents and Chats along the bottom with their counts, `PanelHeader` with Nook's face (`NookMark`) for the Mac menu and
  the gear for Settings, the cards of what waits on you, the shelves, the transcript in turns ("Worked for 1m 3s", "Ran 3
  commands and read 2 files", `lib/transcript.ts`), the docked approval or question, the composer, New session, Nook's
  chat, the Chats tab with its WhatsApp skin (rows swipe to mark read or unread, and to the left for More, pin and archive, a full swipe archiving), and Settings and
  Pull requests pushed on the open tab. Each tab keeps its own back stack, so Back (also Android's) leads where you came
  from, and a tap on the open tab goes back to its list or to its top (`lib/companion-nav.ts`, with tests). Colors are `NookPalette.nookDark` and the type is
  the phone's scale (`views/companion/ui/phone.css`), the icons are the same Lucide set (`lib/lucide.ts`) and agents carry
  the Mac's brand marks (`lib/brand-logos.ts`, generated from `BrandLogo.swift`). The words come from the iPhone's own
  catalog (`lib/i18n/companion-ios.ts`, from `Localizable.xcstrings`). Fonts differ: Android has no SF Pro. As on the
  iPhone, every composer has one layout (`ui/SessionComposer.svelte`): the "+" for pictures and a file at the start of
  the line (`ui/PhotoButton.svelte`), the field (a finger high, growing to its line limit, then scrolling), the
  microphone and Send or Stop at its end, 44 px targets, and the turn's choices as pills with a faint fill on their own
  sideways-scrolling row under the text; placeholders say who it goes to ("Message Anna de Vries", "Message Codex",
  "Steer the agent", "Message for after this turn"). A session's queue sits in a tray tucked against the top of the box
  (Android has no sub-agent strip or suggested next message yet). Bar titles never run under the buttons
  (`ui/NavBar.svelte`): a session shows its title on the first line and "folder · agent · branch" under it, truncated
  in the middle (`ui/MiddleText.svelte`). While you read the end of a conversation it stays above the dock when the
  dock grows (`EndFollow` observes the scroll view's own size).
- **Live:** while the app is in front and the computer lists `stream`, the phone keeps one connection (`subscribe`,
  `ping` every 5 seconds with `foreground`), the open session follows with `watch` (`TimelineDelta` as
  `applyTimeline`) and the open chat with `watchChat`. In the background, or with a computer without `stream`, it asks
  instead (`CompanionClient::stream`, `src-tauri/src/companion/poll.rs`).
- **Requests:** `ClientCall` in `core/src/companion/client.rs` sends every op the phone uses; the phone offers only what
  the computer lists in `features` and allows in `scopes`, and sends `protocolVersion` and `appVersion`.
- **Review and pull requests:** *Changes* in a session's bar (`diff`, line comments into the message as
  `<review_comment>`, `lib/patch.ts`), and Pull requests from the Agents header and a session's menu (`pulls`, `pull`,
  `pullAct` with line comments at the head the phone saw, `pullWork`).
- **Pictures and dictation:** up to two pictures with a message or a new session, made JPEGs under 90 KB on the phone
  (`lib/images.ts`, `images`); the microphone in every composer uses Android's speech recognizer through `MainActivity.kt`
  (`NookAndroid.dictate`), on the device where it can, the words landing in the field (`lib/dictation.svelte.ts`).
- **Also as on the iPhone:** a session's Files (with previews of pictures, PDFs and films) and Terminals, older sessions
  and the Mac's search through them (`history`), *Read the whole message* and *Earlier messages*, snoozing to a time you
  pick, chat pictures and app icons, who read your message, version notices and *Show the update on your Mac*, and
  `nook://` links (a pairing code from the camera, a prompt link opening New session; `lib/prompt-link.ts`).
- **Reaching the Mac:** up to eight paired Macs, one active and the others asked for their sessions every 30 seconds
  ("On <Mac>"); every route the code and the Mac name (`a=`, `endpoints`), the last that worked first, and the relay as
  the last resort (`r=`, `relay`; a WebSocket to `/v1/rooms/<room>?role=phone`); compressed answers (`compression`);
  and an outbox for messages to a session or a chat, new sessions and questions to Nook while the Mac is away (`retry`,
  sent again with the same id, a session message for a day and the rest for an hour, `outbox_max_age`). Code:
  `core/src/companion/client.rs`, `core/src/companion/transport.rs`.
- **Without the Mac:** as on the iPhone (*Without the Mac the app stays usable*), the phone keeps what it saw last of
  each Mac (`lib/companion-cache.ts`, in the app's own storage). It keeps the session list with when the Mac answered it,
  the last five session conversations, what a new session can start with, Nook's chats and the Chats tab, and the
  newest messages of the last eight chats of each kind, all settled. Every tab reads from it while the Mac is away, and
  every conversation shows `OfflineStrip` over its composer. A waiting message says *Not sent yet · waiting for your Mac*,
  the connection line says *Last updated … · not connected*, and a chat it never kept says it opens once the Mac is
  connected.
- **Push notifications:** with a Firebase configuration in the app (`google-services.json`), the phone gives each paired
  Mac its FCM token (`register` with `item` "fcm"; `PairedDevice.pushService`), and the Mac sends that phone's pushes
  sealed through the relay (`RelayPushRequest.service` "fcm", `apps/relay/worker/push.js`) as a data message. The app's
  `NookMessagingService` opens it with the push key the app gave it (`RelayPush.pushKey`, never the pairing key) and shows
  it with Allow / Deny (category `NOOK_APPROVAL_ALLOW`, `NOOK_APPROVAL_DENY`) or Reply (`NOOK_INFO`); a button opens the
  app, which acts on that Mac and shows the session. While pushes come, the app shows no notifications of its own.
- **Tablets and the icon:** at 900 points and wider the list and what you opened sit side by side, as the iPad's split
  view. Touch and hold the app's icon for New session, Ask Nook, Answer a chat and the two sessions that need you most
  (`res/xml/shortcuts.xml`, `NookAndroid.setShortcuts`, links `nook://companion/…`).
- **Diagrams and math:** a Mermaid fence and `$…$`, `$$…$$` or a `math` fence draw as on the Mac (`lib/rich.ts`,
  the same Mermaid and KaTeX versions, loaded only when needed; nothing goes to a server).
- **Widgets:** *Agents* (what works or waits on you, waiting first, at most five, "Out of date" ten minutes after the app
  last heard from the Mac) and *Limits* (each account's plan limits and when they reset), written by the app with every
  list it takes in (`NookAndroid.setWidgetData`, `NookWidgets.kt`); a row opens its session.
- **Not on Android yet:** see [ANDROID-COMPANION-TODO.md](ANDROID-COMPANION-TODO.md), which also lists what the project's
  owner has to set up (Firebase for push, the relay key, testing on a real phone).

## Apple Watch

**Nook on the Apple Watch** (`apps/ios/NookWatch`, embedded in Nook Companion and installed with it) is the quickest way
to steer from your wrist: what needs you, and your answer by voice.

- **What it shows:** one list, with what needs you on top (approvals, questions, failures, limits), then what works,
  then the rest (`WatchSessions.ordered`); archived and snoozed sessions stay out. Above it: *Ask Nook* (dictate a
  question, which starts a new conversation and opens it), your conversations with Nook, and the Chats tab's inbox.
- **What it does:** allow or deny an approval, pick a question's option or answer it in your own words, reply to a
  session, stop its running turn, ask Nook and go on in a conversation, read a chat and answer it where its app takes
  answers from Nook. Every text goes in with the watch's own input: dictation, Scribble or the keyboard
  (`TextFieldLink`). A session or conversation that is open reads again every few seconds while it works.
- **How it talks:** the watch holds no pairing key and never speaks to the computer itself. It hands Nook Companion on
  the iPhone a `CompanionRequest` over WatchConnectivity; the iPhone stamps it, sends it with its own pairing over its
  best route (its outbox for what you wrote, so a reply waits there while the computer is out of reach) and hands back
  the answer, cut down to what a watch shows (`WatchLink.trim`: the recent end of each list, long texts clipped, step
  output, previews and read receipts left out; well under WatchConnectivity's message size). A request wakes the
  iPhone app in the background; it answers without opening a live connection. The watch may only ask for what it shows
  (`WatchLink.allowedOps`); the computer's own scopes for the iPhone still apply.
- **At a glance:** whenever the iPhone's list, the computer's name or the connection changes, the iPhone leaves the list
  in the watch's application context (`WatchSnapshot`, at most every two seconds), so the watch shows it the moment it
  opens, also while the iPhone is out of reach, with how old it is.
- **On the watch face:** a complication (`apps/ios/NookWatchComplication`, circular, corner, rectangular and inline)
  shows how many sessions wait on you, the first of them and how many work (`WatchGlance`), and opens Nook on the
  watch. The watch app keeps that glance in the app group whenever its list changes, and redraws the face only when
  what it shows changed. While a complication is on the face, the iPhone also sends the glance as complication user
  info when it changes (`WatchBridge.sendGlance`, within the system's daily budget), which wakes the watch app, so the
  face stays current with the app closed. A glance older than two hours dims and says when it was last updated.
- **Notifications:** the iPhone's notifications, with their Allow, Deny and Reply buttons, already show on the watch;
  the watch app adds nothing there.
- **Not on Android:** there is no Wear OS app yet.

## Compression

Large messages are compressed before they are sealed (`CompanionWire`, `packages/protocol/Sources/CompanionWire.swift`,
tested in `CompanionWireTests`): timelines, diffs, terminals and file text shrink to a fraction, which matters most through
the relay and on mobile data. Sealed bytes look random and do not compress, so it must happen first.

- **Format:** a compressed message is `"\0NZ"`, the algorithm (`d`: raw DEFLATE, RFC 1951, which Apple's Compression
  framework writes for `COMPRESSION_ZLIB` and every platform reads), the length of the JSON in 4 bytes big-endian, then the
  compressed JSON. JSON never starts with a zero byte, so a reader tells the two apart, and a plain message reads as before.
  A message is compressed only from 2 KB and only when it gets smaller; one that says it opens to more than 8 MB, or opens
  to another length than it says, is refused.
- **Negotiated both ways:** the phone sets `compression` on every request it sends: it opens compressed answers. The Mac
  remembers that flag on the peer (sticky, so follow-up frames without it never drop compression) and compresses answers
  and live updates only then; an older phone never sets it and always gets plain JSON, and an older Mac ignores the
  field. When a Mac lists `compression`, the phone also compresses outgoing requests over 2 KB (e.g. messages with
  attachments or pictures) before sealing.
- The limits of one answer (`linesBudget`, `DiffFileDigest.maxTotal`, `CompanionWorkspace.maxEncodedBytes`) stay as they
  are, so an answer fits one frame for a phone without compression too.
- Nook on Windows and Linux (`apps/tauri`) lists `history`, `compression` and `filePreview` as a computer too, and its
  Android companion sets `compression` (including on heartbeat pings) and opens compressed answers.

## Versions

Most differences between an older Mac and a newer phone (or the other way round) are covered by `features`: the phone only offers what the Mac lists. For changes `features` cannot cover, both sides also say which **protocol version** and **app version** they run (`protocolVersion` and `appVersion` on `hello`, `list` and `subscribe`, both ways; the Mac adds `oldestPhone`, the oldest phone protocol it still supports). A side that sends none is version 1, so older Macs and phones keep working. `CompanionCompatibility` (`packages/protocol/Sources/CompanionCompatibility.swift`, tested in `CompanionCompatibilityTests`) turns that into **ok**, **Mac too old** or **phone too old** (protocol 3 added pull requests, files with a message, snoozing to a moment and `limitResetsAt`; a phone older than the Mac or the other way round that still works gets a quiet *a version behind* notice, `CompanionCompatibility.notice`, and the Mac's Settings › iPhone says when a phone is behind):

- The phone shows *Update Nook on your Mac* or *Update the app* above the Agents list.
- Settings › iPhone on the Mac shows the app version of each paired phone, and says when a phone's app is too old for this Nook.
- *Update Nook on your Mac* in Settings and in the computer menu installs the update from the phone (`installUpdate`, below) when the Mac lists it and the phone may operate there. Otherwise, with a Mac that lists `requestUpdate`, *Show the update on your Mac* opens Nook's update panel on the Mac (`AppUpdater.showPanel`) when an update is ready; that never installs anything and is logged as `companion_update_request`.
- With a computer that lists `installUpdate`, the phone's home shows a **Nook update** card while the computer has one (`HomeDigest.update`: version, number of changes, and whether it is ready, downloading, waiting for agents or failed). **Install** sends `installUpdate`, which needs the `operate` scope, since installing restarts Nook there and stops what its agents do. The computer installs exactly as from its own button. When agents are still working, the update waits (`message` "waiting") and the card offers **Restart now**, which sends `installUpdate` again. A checkout with uncommitted changes installs as the Mac's own **Install** does with its stash box off: the changes the update does not touch stay, the ones it does go into a kept stash. A Mac built from a checkout that needs a decision (another branch, a detached head, local commits, a run from Xcode) opens its update panel instead and answers "blocked". Logged as `companion_update_install` and `companion_update_restart`.

## What a Phone May Do

Each paired phone has its own **scopes** (`CompanionScope`, `packages/protocol/Sources/CompanionScopes.swift`, tested in `CompanionScopesTests`): **read** (sessions, conversations, Today, usage), **approve** (allow, deny, answer questions), **operate** (start sessions, send messages, stop and manage them), **chats** (the Chats tab), **music**, **nookChat** (chatting with Nook), and the opt-in **fullControl** (full control from the phone).

- The standard scopes (`CompanionScope.standard` — everything except `fullControl`) are enabled by default next to the pairing code on the Mac and changed later per phone in Settings › Devices › *What this iPhone may do*. A phone paired before scopes existed gets `CompanionScope.standard`, so `fullControl` is always explicitly opted into per device; a scope name a Mac does not know (from a newer Nook) is ignored.
- Enabling **fullControl** unlocks full parity from the phone: allowing any tool/command/MCP/browser approval (including the Lock Screen *Allow* button on pushes), choosing any agent permission policy (`bypass` included) and `NookAccess.more`, and approving/running Nook action plans and sending mail drafts directly from the Nook tab (`CompanionOp.chatConfirm`, `ChatPlanCard`, `ChatMailCard`, `CompanionFeature.actionCards`).
- One table (`CompanionScopes.table`) says which scope each request needs; connection requests (`hello`, `list`, `subscribe`, `ping`) and the phone's own token registrations always pass. The test fails when a new op has no entry, and an op missing from the table is refused.
- The Mac refuses a request outside the phone's scopes (`notAllowedFromPhone`), leaves out of every answer what the phone may not see, lists only the features it may use, and sends the phone its scopes with every `hello`, `list` and `subscribe` answer. The phone hides what it may not use (approve buttons, the message field, the Chats and Nook tabs). A change on the Mac ends the phone's live connection, so it reconnects and learns at once.

## Security Architecture

- **Device key:** with a computer that lists `deviceKey` (the Mac and the Tauri app on Windows and Linux), the phone
  makes a P-256 signing key of its own for that pairing and tells the computer its public half once, right after
  pairing (`bindKey`). On the iPhone the key lives in the Secure Enclave where the phone has one (`DeviceKeyStore`; a
  software key in the simulator); on Android it lives with the pairing in the app's secret store, for now a private app
  folder without backup rather than the Android Keystore (`apps/tauri/core/src/companion/device_key.rs`). From the computer's "bound" on, every request carries a signature
  over its sealed bytes (envelope field `g`: ECDSA P-256 with SHA-256 over `d|s`, its 64 raw bytes; `CompanionDeviceKey`),
  and the computer refuses an unsigned or wrongly signed request from that phone (`notAllowedFromPhone`, message
  `signature`), except `ping`. A copy of the pairing key alone (a backup, a leaked file) can then no longer act. The
  first key a computer hears for a pairing is the one it keeps; a phone that lost its own is told to pair again.
  Unpairing forgets the key on both sides. A phone or computer from before this sends and takes unsigned requests, as
  before.

- **Out-of-band key exchange:** The 32-byte random key is transferred exclusively via the QR code and never sent over the network. On iOS the pairing key is stored in the Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (`PairingStore`) so notification actions and background wakeups work reliably after first unlock without migrating to another device.
- **End-to-end authenticated encryption:** Every message is sealed with **ChaCha20-Poly1305** (keys derived via HKDF from the pairing key, with device ID and direction bound in the associated data). Anyone on the same Wi-Fi network cannot read session titles or commands, nor modify or forge requests.
- **Replay & rate protection (`RequestGuard`):** Every request carries a timestamp (max 60 s skew; a phone whose clock is further off corrects for it, see *When the Mac is out of reach*) and a unique nonce. The Mac rejects stale or replayed requests and enforces a limit of 120 requests/minute per device, up to 8 concurrent connections, 256 KB max message size, and a 30 s connection timeout.
- **Least-privilege policy (`CompanionPolicy`):** Denying a tool call is always permitted from the phone; by default, **allowing a tool call from the phone is restricted to low-risk operations** (reading/editing files or shell commands classified as safe by `CommandRisk`), while high-risk commands, web actions, MCP tools, Nook action plans and mail drafts wait for approval on the Mac. Turning on **fullControl** for a trusted phone in Settings › Devices lifts these restrictions for that device so you can approve and act on everything from your phone.
- **Starting sessions:** the phone can only start an agent with a connected account in a folder from the Mac's recent projects (never an arbitrary path). Without `fullControl`, a session started from the phone caps *allow everything* (`bypass`) to *accept edits*; with `fullControl`, all permission levels are available. A folder another session works in is refused, as in the composer.
- **Full audit trail:** Every action taken from the phone is recorded in the local SQLite audit log (`companion_allow`, `companion_deny`, `companion_answer`, `companion_send`, `companion_steer`, `companion_stop`, `companion_start`, `companion_ask`, `companion_chat_stop`, `companion_chat_confirm`, `companion_music`, `companion_chat_send`, `companion_chat_read`, `companion_chat_unread`, `companion_ask_queued` for a question that waits in line, `companion_nook_<action>` for every action of `nookChats` (`companion_nook_rename`, `companion_nook_pin`, `companion_nook_archive`, `companion_nook_delete`, `companion_nook_markUnread`, `companion_nook_retry`), `companion_chat_<action>` for every action of `chatActions` (`companion_chat_react`, `companion_chat_forward`, `companion_chat_archive`…), `companion_pr_<kind>` for every pull request action of `pullActions` (`companion_pr_close`, `companion_pr_reply`, `companion_pr_rerunFailed`…), `companion_notify_settings`, `companion_<action>` for every action of `agentsTab` (`companion_pin`, `companion_settle`, `companion_fork`, `companion_delete`, `companion_setEffort`, `companion_unqueue`, `companion_editQueued`, `companion_sendQueuedNow`…), `companion_nook_composer`, `companion_suggestion_run`, `companion_suggestion_dismiss`, an *Always allow* as `always` in the approval log, `companion_update_request`, `companion_update_install`, `companion_update_restart`, `companion_file_preview`, `companion_paired`); a message sent to a chat is also logged as `whatsapp_send`, as from the Mac.

## Staying Connected

The phone keeps one live connection to the Mac while the app is in front, modeled on how remote clients of agent harnesses (such as `pingdotgg/t3code`) keep their connection fast and resilient (single-handshake route racing, parallel resume replacement, liveness watchdogs, zero-drop route upgrades, incremental deltas, and an outbox). Every message on it stays sealed as described above.

- **Routes:** a paired Mac has an ordered list of ways to reach it (`CompanionRoute`): its `.local` name, its LAN IPv4 and IPv6 addresses, and its Tailscale address (IPv4 `100.64/10` and IPv6 `fd7a:115c:a1e0::/48`). The pairing code carries the addresses the Mac has now (`&a=…`), so a phone that cannot resolve the `.local` name still pairs. Routes are ordered local network first, then the tailnet or another VPN, then the internet (`CompanionRoutes.rank`).
- **The Mac shares where it can be reached:** every `hello`, `list` and `subscribe` answer carries `endpoints` (`CompanionEndpoints`: the Bonjour name and the IPv4 and global/ULA IPv6 addresses of its interfaces; Tailscale interfaces are marked as `tailnet`). The phone keeps them as *learned* routes and drops the ones the Mac stops reporting (`CompanionRoutes.merge`), so the Mac's new Wi-Fi address, IPv6 address, or Tailscale address away from home works without pairing again. Routes from the pairing code's host are never dropped. Settings › iPhone shows the addresses on the Mac.
- **Single-handshake route racing:** when connecting (`RouteProbe.connect` on iOS; parallel `connect_best` with a 400 ms LAN head start on Android/Tauri), all routes race simultaneously with a `subscribe` request instead of probing with `list` and opening a second socket. The winning channel is kept live immediately and losing attempts are closed, halving connection setup latency. Earlier routes get a 500 ms head start, after which any route that answered wins. An answer only counts when it opens with the pairing key, so an address that now belongs to another machine is skipped. When nothing answers, Bonjour (`MacFinder`, IPv4 and IPv6) looks for the Mac on another port.
- **Live connection & incremental deltas:** with a Mac that lists `stream`, the phone subscribes (`subscribe` with `deltas: true`). The Mac answers with the initial snapshot, then pushes updates whenever sessions change (at most twice a second, with a growing `seq` the phone checks, so an old message played back cannot turn the list back). With `CompanionFeature.sessionDeltas`, subsequent updates carry only added/changed sessions (`sessionsChanged`), removed IDs (`sessionsRemoved`) and an optional `sessionsOrder` vector (`SessionListDelta`) instead of the full list; streaming session timelines similarly send small `timelineAppend` chunks (`TimelineDelta.append`) when only the last entry grew. Any mismatch self-heals by requesting a fresh snapshot. Other requests travel over the same connection. The phone pings every 5 seconds, runs an unanswered-request watchdog (`CompanionTiming.unansweredRequestCheck`, 3 s) that probes a silent socket whenever an in-flight request sees zero inbound frames, tolerates transient `.waiting` path transitions while already open, and drops a connection that sent nothing back for 15 seconds; the Mac closes one that was quiet for 45 seconds and keeps one live connection per phone. A Mac without `stream` falls back to polling every 5 seconds.
- **Parallel replacement on wakeup & catching up:** when the app comes back to the front (`CompanionWakeup`), iOS may have silently killed the suspended socket. After a break of 10 seconds or more (`replacementDelay = 0`), the phone races a fresh replacement connection in parallel with probing the existing socket; after a shorter glance it probes first and races a replacement if the socket stays silent past 0.75 s (`resumeReplacementAfter`). Whichever answers first wins with a zero-drop handoff, and the phone synchronizes the list, open session, open chat and chat lists (`CompanionClient.resynchronize`). Probe timeouts adapt to route latency (`CompanionTiming.probeTimeout(for:)`: 2.5 s on LAN, 6 s on Tailscale/VPN/relay). The header under each tab's name says the Mac and the state: *live*, *catching up…* while it synchronizes, or *Looking for …* once it has been away for a moment.
- **Chats, live:** with a Mac that lists `liveChats`, the chats follow over the same connection as the sessions: the Chats tab's list (`inbox`) and Nook's conversations (`conversations`) are sent again whenever they change (a new message, someone typing, Nook writing), each only to a phone whose scopes let it see them. A chat opened in the Chats tab is watched (`watchChat`, its id; nil when it closes): its messages and who is typing follow by themselves (`inboxLines` with `inboxChat`), and are watched again after a reconnect. The Mac looks at the chats when Nook's chat inbox, typing or Nook's chats change, at most twice a second, and every 5 seconds. A Mac without `liveChats` is asked as before: the open chat every few seconds and the list every 30.
- **Nook's conversation, live:** with a Mac that lists `liveConversation`, the Nook conversation open on the phone is
  watched (`watchConversation`, its `conversation`; nil when it closes). Its messages follow by themselves while Nook
  writes (`messages` with `messagesConversation`), at most every 150 ms, so the answer streams in as on the Mac, and the
  conversation is watched again after a reconnect. Built for a slow or shaky connection (`ConversationDelta`):
  - While Nook writes, only its new words go (`messageAppend`: the message, the length it had, the words after it),
    a few bytes instead of the conversation. Otherwise only the messages after the last one both sides have alike
    (`messagesAfter`), as the session timeline does.
  - When a phone's connection has not taken more than 24 KB of earlier updates yet (`CompanionTransport.pending`),
    the Mac waits and sends everything that changed meanwhile as one update, so the phone never falls further and
    further behind.
  - After a reconnect the phone names its last finished message (`item`), and only what came after it comes back.
  - An update that does not build on what the phone has is refused, and the phone asks for the conversation again; an
    answer that stays quiet for 6 seconds while Nook writes is asked again from where the phone is. Only a phone with the `nookChat` scope gets it. A Mac without
  `liveConversation` is asked as before: every 1.5 seconds while Nook writes and every 6 seconds otherwise. Nook's
  browser extension follows its side panel's conversation the same way (`docs/BROWSER-EXTENSION.md`). The Android
  companion does the same (`NookChat.svelte`, `applyConversation` and `resumePoint` in `lib/companion.ts`, the fields
  passed through by `core/src/companion/models.rs`), including the 6-second check. The Tauri app as a computer serves
  only the first version of the protocol (no Nook chat) and so has nothing to offer here.
- **Reconnecting:** one supervisor owns retries: exponential backoff with jitter from 1 second up to a minute, reset after a connection stayed up for 30 seconds (`RetryBackoff`). A change of network (Wi-Fi to cellular, another Wi-Fi network) resets route backoff, probes the connection and ends any wait. A live connection that breaks does not show the Mac as offline right away: for 15 seconds (`CompanionTiming.offlineGrace`, `ConnectionGrace`) the phone keeps showing what it has and tries again at least every second, and only a reconnect that keeps failing past that shows it offline. A refusal (a clock that is off, a removed phone) shows at once. Nook on Android does the same for a computer that answered a moment ago (`OFFLINE_GRACE` in `core/src/companion/client.rs`).
- **Zero-drop upgrade to a better route:** while connected over a later route (Tailscale or relay), the phone checks earlier routes starting every minute, backing off exponentially up to 15 minutes for routes that stay repeatedly silent (`SilentRouteBackoff`, reset immediately on network change or wakeup). When a better route answers, the phone opens and subscribes the new channel *before* closing the old one, so moving from relay back to Wi-Fi has zero dropped frames. A route that answered but then failed to connect is left alone for 5 minutes (`RouteCooldowns`), so a flaky network cannot bounce the connection.
- **Outbox and retries:** with a Mac that lists `retry`, what you write goes through an outbox on the phone (`CompanionOutbox`, a protected file): a message to a session, a new session, a question to Nook and a message to a chat. Each shows where it belongs as waiting (in its session; *New session · waiting for your Mac* at the top of the Agents list; *New chat · waiting for your Mac* in the Nook tab, or dimmed in its chat; dimmed in a chat of the Chats tab; a long press lets it go), goes as soon as the Mac answers, and keeps its request id. A new chat whose first question waited becomes that chat once the Mac took it. The Mac remembers its answer to every request that changes something (`CommandReceipts`: messages, approvals, answers, stops, starts, questions to Nook, chat messages and marks, the player, session management and token registrations), so a repeat of the same id (a lost answer, a message sent again from the outbox) gets that answer and is never carried out twice; a repeat that arrives while the first is still running waits for its answer. The repeat must still be fresh and within the rate. The Mac keeps at most 256 answers per phone, the least recently asked for dropped first, each for at most 25 hours (longer than a message may wait in the outbox). A message to a session that waited more than a day is dropped; a new session, a question to Nook or a chat message after an hour, since started or sent much later it would surprise more than help (`CompanionOutbox.maxAge(for:)`). A refusal that will not pass (a folder another session works in, no brain on the Mac) takes a new session, a question or a chat message out of the outbox with why, so it never holds up what waits behind it; only a busy session keeps a message waiting (`CompanionOutbox.waitsAfter`). Approvals, answers and stops never wait in the outbox: they mean something only now (a button on a notification is the one exception, see below).

## When the Mac is out of reach

What keeps the phone useful while it cannot reach the Mac, or reaches it late (`packages/protocol/Sources/CompanionResilience.swift`, tested in `CompanionResilienceTests`; on the phone `CompanionStores.swift` and `CompanionClient.swift`).

- **Buttons on notifications reach their Mac from anywhere.** A push names the pairing it went out for (`mac` under `nook`, `APNsPayload.make`, and in the sealed relay content, `RelayPushContent.mac`): the pairing key's public identifier, which the Mac knows the phone by and the phone knows the Mac by. Allow, Deny and Reply go to that Mac, also when another Mac is active and from a cold start (the pairings are read again once the phone is unlocked; the buttons ask to unlock, since the pairings only open then). With a live connection to that Mac the request goes over it; otherwise the app keeps running in the background for it (`beginBackgroundTask`), looks for the best route over all of that Mac's routes, Tailscale and the relay included (`RouteProbe.pick`, with a `list`), and sends the request once over the route that answered. When nothing answers it posts a notification of its own, *Couldn't reach <Mac>. Tap to try again.* A Deny or a Reply is kept for 15 minutes (`NotificationRetries`, `companion-notification-retries.json`) and tried again on that tap, when the app comes to the front and when the phone connects to that Mac; a Reply also waits in that Mac's outbox. The request keeps its id, so trying again is safe (`CommandReceipts`). An Allow is never kept: allowing later than you meant is another decision; its notification says to answer again.
- **No stale notifications.** On every list a Mac answers, the phone removes the delivered notifications of that Mac about an approval or a question that no longer waits (answered on the Mac or elsewhere), and sets the badge to what still waits on the active Mac (`DeliveredNotifications`). A notification from a Mac that does not name itself counts as the active Mac's only when the phone is paired with one Mac.
- **What the phone saw last.** The phone keeps, per Mac, the last list with the time the Mac answered it, what a new session can start with, the conversations of the last five sessions that were open (the newest 200 entries each), Nook's chats and the Chats tab's chats with the messages of the last eight of each kind that were open (the newest 200 each) in `companion-cache-<id>.json` (readable after the first unlock; `CompanionCache`, `CacheStore`). Chats are kept settled: an answer that was still streaming, Nook busy writing, or someone typing is never kept as still going. A cache written by an older build still opens, with what it did not keep empty. At launch they show at once; while the Mac cannot be reached every tab says *Last updated HH:mm · not connected*, so it never looks live, and a live answer always replaces it (an older list never replaces a newer one). With a Mac that lists `resume`, opening a session sends the last entry the phone has with `watch` (`item`), and the Mac answers with that entry and what came after it (`TimelineDelta.resume`), so only the change travels.
- **A clock that is off.** The Mac refuses a request more than 60 seconds off its clock (`stale`). A Mac that lists `clock` says its own time with that refusal (`macTime`); the phone keeps the difference per Mac, at most a day either way (`CompanionClock`, `ClockOffsets`), adds it to the time of every later request to that Mac, and tries again at once. A `stale` refusal that does not correct itself waits the longest backoff (up to a minute) instead of asking again every second.
- **Removed on the Mac.** With `revoke`, a Mac that removes a phone (Settings › Connections › iPhone) first sends it, over its live connection, an update with `revoked` (sealed with its key, which the Mac forgets a moment later). From that moment the Mac refuses anything else from the phone, so a lost phone cannot slip in a last request while the message goes out. The phone stops looking for that Mac, ends its Live Activities, forgets its push key, its outbox and what it kept of it, and says *<Mac> removed this iPhone. Pair again to use it from here.* (on the pairing screen, or above the list when another Mac is still paired). A phone that is not connected when it is removed finds out the old way: the Mac no longer answers it.
- **No push for what is on screen.** With `foreground`, the phone says with `subscribe` and its probes whether the app is in front, and that it went to the background. The Mac leaves out the push for a phone that is connected live, in front, and heard from in the last 10 seconds (`ForegroundPolicy`): the live connection already shows it. A phone that goes quiet gets its pushes again.

## Away from Home

From a café, a train or mobile data the phone reaches the Mac in one of two ways. Both keep every message sealed end to end with the pairing key, and both are routes like any other: at home the phone moves back to the local network by itself.

- **Tailscale:** install Tailscale on the Mac and on the iPhone, signed in to the same account. The Mac reports its Tailscale address (an address in 100.64/10 on a `utun` interface) and the phone keeps it as a route. Settings › iPhone on the Mac says whether Tailscale runs and at which address; without it, it says what to install. Nothing else to set up.
- **A relay, with one switch:** Settings › iPhone › *Away from home* › **Reach this Mac away from home**. No Tailscale and no port on the router: the Mac connects out to the relay, and the phone meets it there.
  - **On by default** in a build that carries Nook's relay, so a phone works away from home (and can even pair there) without setting anything up. A choice the user made wins: whoever turned the switch off keeps it off (`CompanionRelay.enabled`, tested in `CompanionRelayTests`; on Windows and Linux `relay_enabled_by_default` in `core/src/companion/store.rs`, which remembers whether the switch was ever set in `relay_chosen`; in a file from before that field, the switch on, an own relay picked or an address filled in counts as a choice, and only the untouched default follows the build). A build without Nook's relay starts with it off until the user sets up their own.
  - **Nook's relay** (the default, in builds that carry one): nothing else to do. Nook's relay is `apps/relay`, deployed by the `relay-deploy.yml` workflow; its address reaches the app through the build setting `NOOK_RELAY_URL` (Info.plist `NookRelayURL`, set in `release.yml` from the repository variable of the same name). A build without it offers only your own relay.
  - **Your own relay** on a free Cloudflare account, set up from Settings without a command line: **Open Cloudflare** opens Cloudflare's token page with the permissions filled in (deploying Workers, reading the account); paste the token and click **Set up**. Nook (`CloudflareRelayDeployer`) uploads the relay's code that ships inside the app (`Resources/worker`, from `apps/relay/worker`), turns on its `workers.dev` address (creating the account's subdomain when it has none), waits until it answers, and switches to it. The token stays in the Keychain, so a relay Nook set up gets the relay code of each new Nook version by itself. A relay deployed some other way (`npx wrangler@4 deploy`, see [`apps/relay/README.md`](../apps/relay/README.md)) is entered under *I already have a relay*.
  - **Rooms & Mac authentication:** the Mac keeps one outgoing WebSocket per paired phone (and one for an open pairing window, so a phone can even pair away from home), in a room named after the pairing key (`CompanionRelay.room`: the first 16 bytes of HMAC-SHA256 of the key, so the room tells nothing about the key). The Mac also authenticates its room connection and push requests with `CompanionRelay.macAuthToken(forKey:)` (a separate HMAC domain), bound on first use by the relay Durable Object so knowing the room ID alone cannot hijack the Mac slot or send pushes. When the Mac reconnects, the relay closes any stale previous Mac socket with close code `4000` (`REPLACED`) so the older connection does not fight the new one. A phone connects to the same room; the relay numbers each phone connection and passes bytes (`RelayMux`: `[kind][connection][payload]`).
  - **What the relay sees:** which room talks, when and how much. It cannot read titles, messages or commands, and cannot forge or change a request (the seal, the freshness check and the replay guard work as on the local network). A phone that comes while the Mac is not connected is told so at once (close code 4404), so it tries the next route.
  - **How phones learn it:** the pairing code carries the relay's address (`&r=…`), and every `hello`, `list` and `subscribe` answer says which relay the Mac uses (`relay`, empty when none), so a phone paired before picks it up the next time it connects at home. The relay route is always the last resort, after every direct route.
  - **Keep-alive:** the Mac sends `ping` every 30 seconds, answered by the relay without waking the room (an idle connection costs nothing), and replaces a socket that heard nothing for 75 seconds; it reconnects with the same backoff as the phone. Cloudflare closes a long-lived socket now and then (code 1001, every few minutes to hours): after a socket that stayed up for 30 seconds the Mac (and Nook on Windows and Linux) connects again within half a second (`RetryBackoff.afterStable`) instead of after one or two, so a phone through the relay is back before its grace runs out.
- The phone shows how it is connected (local network, Tailscale, relay) in the Agents menu, and, when it cannot reach the Mac, what to set up for away from home.

## When It Does Not Connect

- **On the phone:** *Why can't I connect?* (under the banner while the Mac cannot be reached, and *Check the connection* in the Agents menu) checks every route once more, in detail (`RouteDiagnostics` in `apps/ios/NookCompanion/CompanionConnection.swift`): nothing reachable, something that answers without this pairing's key, a connection the Mac closes without a word (it no longer knows this phone), the relay's close code (4404: the Mac is not connected to the relay; 4429: the room is full), a refusal (a clock too far off), or an answer and how long it took. `CompanionDiagnosis` (`packages/protocol/Sources/CompanionDiagnosis.swift`, tested in `CompanionDiagnosisTests`) turns that, with the last refusal of the live connection and the version check, into one headline, each hop on the way (this iPhone, the local network, Tailscale, the relay, Nook on the Mac) as works / failed / not checked, and the steps to fix it.
- **On the Mac:** Settings › iPhone › *Away from home* › **Test relay** sends a `ping` into a paired phone's room on the relay, sealed with that phone's key, and waits for this Mac's own answer to come back the same way: the whole path the phone takes from away. It shows the round-trip time, or what failed (the relay cannot be reached, the Mac is not in the room, no answer in time), with the same model.

## Diagnostics

The Mac and the phone each keep a local log of how the companion connects (`CompanionDiagnosticsLog`, `packages/protocol/Sources/CompanionDiagnosticsLog.swift`, tested in `CompanionDiagnosticsLogTests`): one JSON object per line, at most 256 KB with one older file kept (`companion-diagnostics.ndjson` in Nook's support folder on the Mac, in the app's Application Support on the phone).

- **What it records:** on the phone the route chosen (its kind, never its address), unreachable attempts, refusals, closed and failed connections with how long they lasted, wakeups, network changes, moves to a better route, Mac switches and each "Why can't I connect?" result; on the Mac refusals (with the clock difference), pairings, live connections that opened or closed, the relay rooms connecting and closing (with the close code), relay reconnects and *Test relay* results.
- **Copy diagnostics** (Settings › iPhone on the Mac; "Why can't I connect?" on the phone) puts a copy on the clipboard with a short header (versions, what is set up, each phone's app version and scopes). Every line is redacted first (`CompanionRedaction`): IPv4 and IPv6 addresses become the kind of network (`<lan>`, `<vpn>`…), `.local` and `.ts.net` names and relay addresses become placeholders, and ids, rooms, keys and tokens are removed.
- Nothing is sent anywhere: the user decides where to paste it.

## Keeping the Mac Awake

A Mac that sleeps drops its connection to the relay and to Tailscale, so the phone cannot reach it any more than one that is off. Settings › iPhone › *Away from home* › **Keep this Mac awake** (`KeepAwake`, rules in `KeepAwakePolicy`, tested in `KeepAwakePolicyTests`):

- **While agents work** (the default): while a session works or waits on you (an approval, a question), for five minutes after the last one, and while an iPhone is connected live, so a follow-up from the phone still finds the Mac.
- **Always:** whenever the companion is on.
- **Off.**

On the power adapter Nook holds off all sleep (`PreventSystemSleep`), which keeps a MacBook awake with its lid closed too; on battery only idle sleep (`PreventUserIdleSystemSleep`), only for work or a connected phone (never for *Always* alone), and never below 20% charge. The screen still turns off. The assertions are named "Nook: keeps this Mac reachable for your iPhone" (`pmset -g assertions`), and Settings shows why the Mac is kept awake right now. When the Mac wakes or changes networks it connects to the relay again at once instead of waiting for the keep-alive to notice. A Mac that is shut down cannot be reached at all: messages to a session wait in the phone's outbox (up to a day) until it is back.

## A Windows or Linux PC as the Server

Nook for Windows and Linux (`apps/tauri`) can be the computer the phone pairs with, and can be left running as an always-on server for it (Settings › Companion › *Always reachable*), as t3code runs its server as a background service:

- **Away from home:** the same relay as the Mac (Nook's, or your own address), with a room per paired phone and one for the pairing window, the relay in the code and in every answer (`core/src/companion/relay.rs`). Its LAN and Tailscale addresses go in the code and in every `hello`/`list` answer, so the phone follows a new address without pairing again.
- **Keep this computer awake:** the same rules as the Mac (`core/src/companion/keep_awake.rs`); `SetThreadExecutionState` on Windows (a closed lid follows the power plan), `systemd-inhibit` on Linux.
- **Keep Nook running:** Windows registers a Task Scheduler task that starts `nook --background` at sign-in and every minute (`IgnoreNew`: a second Nook ends at once in the single-instance check, without a window), so Nook comes back within a minute when it stops; Linux enables a systemd user service in the graphical session with `Restart=on-failure`. Nook runs in your session: lock the screen instead of signing out.
- **The same companion as with a Mac.** The PC keeps the phone's connection open (`subscribe`: the sessions, the open
  session's conversation, Nook's conversations and the Chats tab follow by themselves, `core/src/companion/live.rs` and
  `server.rs`), keeps the answer of every request that changes something so the phone's outbox can send it again
  (`retry`), and answers what the Mac answers, area by area in `src-tauri/src/companion/`: starting sessions, their
  conversations, older sessions, renaming and archiving, steering, pictures, diffs, terminals and files (`remote.rs`),
  Home, usage and music (`home.rs`), the Nook update (`requestUpdate` and `installUpdate`, listed only when the copy
  updates itself, from `updates.rs`), chatting with Nook through the main window's own path, without bringing its window
  to the front (`nook_chat.rs`), the Chats tab (`inbox.rs`) and pull requests (`pulls.rs`). Every answer says
  `platform` ("windows" or "linux"), so the phone shows the PC with its own icon beside the Macs.
- **What the PC does not list, because the app cannot do it yet:** `liveActivity` and push to start (no Live
  Activities from the PC), `appIcons`, `preview` (the dev server's page), and
  `attachments`. Snoozing a session and the main thread are not offered (the Tauri workspace has neither); a message to
  an agent in a terminal stays in the terminal; the Chats tab covers WhatsApp, the one chat app the PC links; pull
  requests are GitHub's, and *Work on this* is refused because the workspace cannot check a pull request out in a
  worktree yet.

- **A machine for the Mac's sessions.** The same server pairs another computer with a machine code
  (`nook://machine`, `PairingLink.machine`), which a phone refuses. That computer gets no scopes; it asks `machine`
  (its SSH key in, the user and agents out, `MachineDigest`) and `tunnel` (the connection becomes SSH's own after the
  answer, straight or through the relay). See WORKSPACE-AGENTS.md, *A Nook computer as a machine*. The Mac and
  `nook-host` refuse both.

## A Headless Machine as the Server (`nook-host`)

`nook-host` (`apps/tauri/host`) is Nook for a machine without a screen, as t3code's remote server: it runs coding agents in its own workspace (`~/.nook-host`, or `--data`/`NOOK_HOST_DATA`, apart from a desktop Nook on the same machine) and serves them over this same protocol. Pairing, sealing, device keys, scopes, the relay and the reach list are the Companion's own (`core/src/companion`); the host only adds its sessions (`host/src/backend.rs`) and a command line (`host/src/main.rs`):

- `nook-host serve [--port N] [--public-host HOST] [--relay URL]` listens, and prints a one-time pairing code with a QR code in the terminal when nothing is paired yet; `nook-host pair` prints a fresh one. The code carries the LAN addresses first, then the `.local` name, the Tailscale addresses (`tailnet`), the public host when given, and the relay while its room is open (`host/src/reach.rs`); the host looks at its network every minute, so a client follows a new address without pairing again.
- `nook-host devices` and `nook-host revoke <id>` list and unpair devices. Secrets (pairing and device keys) live in an owner-only file (`secrets.json`, 0600, in a 0700 folder), since a server has no keyring.
- `nook-host project add|remove|list <folder>` shares a folder. A paired device starts sessions only in a shared folder, at most with "allow edits" (`phone_permission`), never with "allow everything"; it may list, approve, answer, send, stop and read a conversation (`start`, `timeline`). Each agent uses its own login on the host. Nook's browser and page tools are not offered there: those live in a desktop Nook.
- Not yet: a desktop Nook pairing with a host and picking it under "Runs on" (Nook reaches other machines over SSH today, `docs/WORKSPACE-AGENTS.md`), diffs, terminals and files from a host, and running `nook-host` as a service (use systemd or Task Scheduler for now).

## Scope & Intentional Boundaries

- Works on the same local network, over Tailscale or another VPN, and through a relay: Nook's own, or one on your own Cloudflare account (see *Away from Home*). Either way the relay only passes sealed bytes; without Tailscale or a relay, the Mac is reachable only at home. Using a relay is opt-in.
- **Without the Mac the app stays usable.** Every tab reads from what the phone kept (above): the sessions and their conversations, Nook's chats, the Chats tab and pull requests. What you write (a message to a session, a new session, a question to Nook, a chat message) waits in the outbox and goes once the Mac answers; while the Mac cannot be reached every conversation keeps an amber strip in sight over its composer, or over what waits on you (`OfflineStrip` in `ComposerDock`): offline, no new messages or updates come in, last updated at what time, and that what you send is not sent yet but waits on this iPhone (a read-only chat says only the first; an approval says the answer reaches the agent once the Mac is connected). The New session sheet says the session does not start yet, the lists add that nothing new comes in under *Last updated*, and each message that waits says *Not sent yet · waiting for your Mac* under it, in a session, a Nook chat and a chat of the Chats tab alike. With a Mac that does not list `retry` nothing can wait, so the composers and Start are off until it is connected again. A chat or a conversation the phone never kept says it opens once the Mac is connected, instead of loading forever. The work itself cannot happen on the phone: the agents run on the Mac and the chat accounts are linked there.
- Interactive actions (approve, answer, stop) require a connection to the Mac; push notifications arrive anywhere with internet access, and their buttons look for the Mac over every route, the relay included (see *When the Mac is out of reach*). What you write waits in the outbox instead.
- Nothing runs in the background on the phone: the live connection exists while the app is in front, and pushes cover the rest.
- The Mac listener only runs when **iPhone Companion** is enabled in Settings.

## Code Locations

- **Shared protocol:** `packages/protocol/Sources/CompanionModels.swift` (protocol, framing, policy rules; tested in `CompanionModelsTests`), `CompanionRoutes.swift` (routes, backoff, wakeups, outbox, receipts; tested in `CompanionRoutesTests`), `CompanionResilience.swift` (clock offset, stale notifications, notification retries, the phone's cache, resuming a conversation, the foreground rule; tested in `CompanionResilienceTests`), `PromptLink.swift` (`nook://prompt` links, tested in `PromptLinkTests`), `CompanionSeal.swift` (CryptoKit ChaCha20-Poly1305), `WebhookSecurity.swift` (SHA-256 / HMAC).
- **macOS app:** `apps/macos/Services/Companion/CompanionServer.swift` (`NWListener` + Bonjour `_nookcompanion._tcp`), `CompanionServer+Remote.swift` (starting sessions, timelines, Nook chats), `CompanionServer+Home.swift` (home, usage, player), `CompanionServer+Chats.swift` (the Chats tab, from the same `ChatsEntry.all` list as on the Mac), `CompanionStore.swift` (paired devices & pairing window), `apps/macos/App/Settings/CompanionSettings.swift`.
- **Live Activities:** `packages/protocol/Sources/CompanionLiveActivity.swift` (phases, attributes, content, `LiveActivityPlanner`, `LiveActivityPayload`; tested in `CompanionModelsTests`), `apps/macos/Services/Companion/CompanionNotifier.swift` and `APNsClient.swift` (the pushes), `apps/ios/NookActivity/` (the widget extension), `apps/ios/NookCompanion/LiveActivities.swift` (tokens, the switch, updates while the app is open).
- **Away from home:** `packages/protocol/Sources/CompanionRelay.swift` (rooms, relay addresses, `RelayMux`; tested in `CompanionRelayTests`), `apps/macos/Services/Companion/CompanionRelayClient.swift` (the Mac's rooms, Nook's or your own relay), `CloudflareRelaySetup.swift` and `CloudflareRelayDeployer.swift` (setting up your own relay from Settings; tested in `CloudflareRelaySetupTests`), `KeepAwake.swift` and `KeepAwakePolicy.swift` (keeping the Mac awake), `RouteLink` in `apps/ios/NookCompanion/CompanionConnection.swift` (the phone's WebSocket), and the relay itself in `apps/relay` (tested with `npm test`).
- **Staying connected:** `apps/macos/Services/Companion/CompanionEndpoints.swift` (the Mac's addresses), the live connections in `CompanionServer.swift`; on the phone `apps/ios/NookCompanion/CompanionConnection.swift` (`CompanionChannel`, `RouteProbe`) and the supervisor in `CompanionClient.swift`.
- **Pull requests, share, widgets:** `packages/protocol/Sources/CompanionPullRequests.swift`, `CompanionShare.swift` (snooze moments, `SharedItem`, `ShareQueue`, `ShareTargets`), `CompanionUsageWidget.swift` and `CompanionAgentWidget.swift` (tested in `CompanionPullRequestsTests`, `CompanionShareTests`, `CompanionUsageWidgetTests`, `CompanionAgentWidgetTests`); the phone's Foundation-only logic in `apps/ios/Core` (tested in `PhoneCoreTests`); `apps/ios/NookShare/` (the share extension), `apps/ios/NookActivity/UsageWidget.swift` and `AgentActivityWidget.swift`.
- **Older sessions, previews, compression:** `packages/protocol/Sources/CompanionHistory.swift` (pages, cursors, search words), `FileChunk` and `FileAssembly` in `CompanionWorkspace.swift` (tested in `CompanionHistoryTests`), `CompanionWire.swift` (tested in `CompanionWireTests`); on the Mac `history` in `CompanionServer.swift` and `fileData` in `CompanionServer+Remote.swift`; on the phone `CompanionClient+Extras.swift`, `CompanionViews.swift` (the *Older* shelf) and `FilePreviewViews.swift`.
- **Apple Watch:** `apps/ios/Core/WatchLink.swift` (what the watch and the iPhone say to each other, tested in `PhoneCoreTests`), `apps/ios/NookCompanion/WatchBridge.swift` (the iPhone's half), `apps/ios/Core/WatchGlance.swift` (the complication's glance, tested in `PhoneCoreTests`), `apps/ios/NookWatch/` (the watch app), `apps/ios/NookWatchComplication/` (the complication).
- **iOS app:** `apps/ios/NookCompanion/` (XcodeGen project in `apps/ios/project.yml`; see [`apps/ios/README.md`](../apps/ios/README.md)).

## Shared Fixtures

The wire format is pinned by golden fixtures in `packages/protocol/Fixtures` that every implementation reads in its own tests, so the Mac, the iPhone app, the Tauri app and the relay cannot drift apart: requests and responses as they travel, sealed frames with a fixed key and nonce, the 4-byte framing, relay rooms, mux frames and close codes, and pairing links (valid and refused).

| Fixture | Swift (`CompanionFixturesTests`, Mac and iPhone share the code) | Rust (`apps/tauri/core/src/companion/fixtures.rs`, `cargo test`) | Relay (`apps/relay/test/fixtures.test.js`, `npm test`) |
| --- | --- | --- | --- |
| `requests.json` | all | the `core` ones (approve/answer/send/stop/register) | — |
| `responses.json` | all | the `core` ones; unknown fields ignored | — |
| `sealed.json` | yes (CryptoKit: on a Mac, not in the Linux core tests) | yes | — |
| `framing.json` | yes | yes | — |
| `pairing.json` | yes, with alternates and relay | host, port, key, name | — |
| `relay.json` | rooms, mux, close codes | — | rooms, mux, close codes |

A change to the wire format starts with the fixture; each implementation's test then says what still needs to follow.
Every request type (`CompanionOp`) has at least one entry in `requests.json`: `CompanionFixturesTests` fails for one
that has none.

## Direct APNs Push Notifications

Nook sends push notifications directly from your Mac without any intermediary server: your Mac signs the APNs JWT using your own Apple Developer `.p8` key and sends it straight to Apple (`api.push.apple.com`).

**One-time setup (Apple Developer account):**
1. Enable **Push Notifications** for the `nl.imdigital.nook.companion` App ID (or your custom bundle ID) in *Certificates, Identifiers & Profiles › Identifiers*.
2. Create an APNs key (*Keys › + › Apple Push Notifications service*) and download the `.p8` file. Note your **Key ID** and **Team ID**.
3. In Nook on your Mac (**Settings › iPhone Companion › Push Notifications**), enter your Key ID and Team ID and import the `.p8` file (stored in the macOS Keychain). Click **Send Test Notification** to verify.
4. On your iPhone, allow notifications when prompted. The app sends its push token (encrypted) to your Mac.

**Privacy:** Because push payloads pass through Apple's APNs servers, Nook sends only the agent name and status by default (e.g., `"Claude Code · Waiting for your approval"`). Session titles are omitted unless you explicitly opt in, and commands, file paths, or answers are never included in push payloads. Besides the text, a push carries ids only: the session, the approval or question, and the pairing's public identifier (`mac`, the first 8 bytes of the pairing key's SHA-256, which tells nothing about the key) so its buttons reach the right Mac.

## Live Activities

While a session works on the Mac, Nook Companion shows it as a **Live Activity** on the Lock Screen and in the Dynamic Island: one per session, with its project, title, agent and model, and its phase: **working** (with a running timer), **waiting for you** (an approval or a question), **done** or **failed**. A tap opens the session in the app. It needs no cloud relay.

**How it runs**

- The phone hands the Mac its tokens with the `liveActivity` request (`LiveActivityRegistration`): the **push-to-start token** (iOS 17.2+) and the **update token** of every activity on the phone. It only does so with a Mac that lists the `liveActivity` feature, so an older Mac never sees the new request; an older phone simply never registers.
- On every change of a session (and every 15 seconds) the Mac's `LiveActivityPlanner` works out, per phone, what to send: **start** when a session begins to work, **update** when its phase changes, **end** when it is done or failed or gone from the list. The pushes go straight to Apple with the user's own APNs key (the same setup as notifications), with `apns-push-type: liveactivity` and the topic `nl.imdigital.nook.companion.push-type.liveactivity`.
- **A finished result stays up to 15 minutes**: the end push carries a dismissal date 15 minutes out, so it disappears on time even when the Mac is gone by then.
- **A stale date** 10 minutes out goes with every start and update, and a working session gets a quiet (priority 5) refresh every 4 minutes that moves it on. When the Mac sleeps, quits or loses the network, the activity reads **Out of date** instead of claiming the agent still works.
- **Rate limits:** a phase change goes out at once (priority 10) but not within 5 seconds of the previous push; a new title or model waits 30 seconds; at most 5 activities at once; a session whose activity just ended does not get a new one within a minute. Start and end pushes (and failed pushes) are logged as `companion_live` in the audit log; a token Apple refuses is dropped.
- While the app is open it keeps the activities current itself with the same rules, and starts them when the Mac cannot (no push set up, or iOS before 17.2). A session gets one activity: a twin from a push-to-start that crossed a local start is ended.

**Turning it off:** *Live Activities* in the menu under Nook's orb on the phone. Off ends every activity and sends `off`: the Mac forgets the phone's tokens and sends nothing until it is turned on again. iOS's own switch (Settings › Nook Companion › Live Activities) works too. On the Mac, Live Activities need push notifications set up and on (Settings › iPhone Companion › Push Notifications).

**Privacy:** Live Activity pushes pass through Apple like notifications, and follow the same choice: the session title and folder are only sent when **Include session title** is on. Otherwise a push-started activity shows the agent and its phase; one the app started itself keeps the title it had. Commands, files and answers are never sent.

## Push through Nook's relay

For a Mac without an Apple developer account: **Settings › iPhone Companion › Push Notifications › Send through ›
Nook's relay**. It is the default when the build carries Nook's relay and you have not set up your own key; **My own
APNs key** keeps the direct path above.

How it works (end to end sealed):

1. For each paired phone, the Mac seals what the notification says (title, text, category, session and item ids, badge)
   with `CompanionSeal`, unchanged, using a **push key** derived from that phone's pairing key
   (`HMAC-SHA256(pairingKey, "nook-companion-push-v1")`, `RelayPush.pushKey`). The collapse id is a keyed hash too.
2. It posts the phone's device token, its room and the sealed blob to the relay's `POST /v1/push`
   (`apps/relay/worker/push.js`). The relay limits pushes per room and per device token, logs nothing, signs an APNs
   request with Nook's own APNs key (Worker secrets) and sends Apple a generic alert ("Nook needs you") with
   `mutable-content` and the blob under `nook-sealed`.
3. On the phone, the **Notification Service Extension** (`apps/ios/NookNotifications`) opens the blob with the push key
   and writes the real title, text, buttons, thread and badge. Without a key that opens it, the notification says
   "Nook needs you".

The app keeps the push keys (never the pairing keys) in one Keychain item in the app group's access group
(`group.nl.imdigital.nook.companion`), readable after the first unlock so a push that arrives while the phone is locked
can still be opened (`PushKeyStore`). They are written when you pair and on every launch, and removed with the
pairing. Because the text is sealed, it is safe for the relay; it still follows **Include session title**.

**Setup for whoever runs the relay** (Nook's own, or yours): put the APNs key of the team that signs the companion app
into the Worker as secrets (`APNS_KEY`, `APNS_KEY_ID`, `APNS_TEAM_ID`, optionally `APNS_TOPIC`; see
[`apps/relay/README.md`](../apps/relay/README.md#push-through-the-relay)). Without them `POST /v1/push` answers 501 and
the test button reports it. The companion app and its extension need the App Group
`group.nl.imdigital.nook.companion` enabled on both app ids (`nl.imdigital.nook.companion` and
`nl.imdigital.nook.companion.notifications`) in *Certificates, Identifiers & Profiles*. Pushes only reach phones running
a companion app signed by that same team: a self-built companion with another bundle id needs its own key and the
direct path.

With `CompanionFeature.liveRelayActivity`, **Live Activities** also work through the relay (`POST /v1/push` with `kind: "liveactivity"`, `RelayLiveActivityRequest`, authenticated with `macAuthToken`) so Lock Screen and Dynamic Island updates work without a personal Apple Developer account (still obeying **Include session title**). Code: `packages/protocol/Sources/RelayPush.swift` and
`RelayPushSeal.swift` (tested in `RelayPushTests`, with a vector made outside Swift), `apps/macos/Services/Companion/RelayPushClient.swift`,
`apps/relay/worker/push.js` (tested with `npm test`), `apps/ios/NookNotifications/NotificationService.swift` and
`apps/ios/NookCompanion/PushKeyStore.swift`.
