# Nook for iOS (`NookCompanion`)

This directory contains **Nook Companion**, the iPhone app that shows which coding-agent sessions on your Mac need your attention, with support for approving or denying tool calls, answering questions, sending follow-up messages, and stopping sessions. It is Nook's panel made for iPhone, laid out as the Mac's panel with its three tabs along the bottom: Nook (home and chat with Nook), Agents (sessions you can start and follow) and Chats (your chat apps). Settings (your Mac and the connection, this iPhone's choices, plan usage, pairing) opens from the gear in every tab's header and Pull requests from the Agents header, each pushed on that tab with a Back button. On an iPad with room the tabs become a split view, a section's list beside what you opened (see *iPad* in `docs/COMPANION.md`). It communicates directly with Nook on your Mac over your local Wi-Fi network; see [`docs/COMPANION.md`](../../docs/COMPANION.md).

## Building

```sh
brew install xcodegen
cd apps/ios
xcodegen
open NookCompanion.xcodeproj
```

Select an iPhone simulator (or, for a physical device, put your Apple Developer Team in `Config/Signing.local.xcconfig`: `DEVELOPMENT_TEAM = YOURTEAMID`, see `Config/Signing.xcconfig`) and press `⌘R`. `NookCompanion.xcodeproj`, `Info.plist`, and the `.entitlements` file are generated from [`project.yml`](project.yml) and are ignored by Git.

## Structure

```text
NookCompanion/   SwiftUI app: QR pairing, session list, inline actions, APNs push notifications
  Theme.swift            `Theme` = the Mac's `NookTheme`, plus how a session's state reads and the system bars
  ThemeViews.swift       cards, section headers, status pills and banners, built on the parts shared with the Mac
  PanelComponents.swift  the panel's header and tabs, the search field, the composer and starters
  DropdownViews.swift    the Mac's composer dropdowns: a sheet sized to its rows on an iPhone, a popover on an iPad
  CompanionViews.swift   root (Nook, Agents, Chats), pairing, session overview
  OverviewViews.swift    the calm overview on the Nook tab: what waits on you, what works, what is unread, and For you
  ConversationScroll.swift  the one scroll view every conversation reads in: opens at the end, follows only there
  SettingsViews.swift    Settings (pushed from the header's gear): your Mac and the connection, this iPhone, usage, pairing, about
  SessionViews.swift     a session as a conversation, starting a new session
  ChatViews.swift        Nook's own chats as the Mac lists them, their menu, the archive, shared bubble and composer
  NookHomeViews.swift    the Mac's home on the Nook tab: one calm glance card with only the lines that have news (next meeting, music, agents at work, a limit running full)
  CompanionClient+NookChats.swift  the home, the player, the archive and the conversation menu (`nookChats`)
  InboxViews.swift       the Mac's Chats tab: every chat app in one list, by view, app and day, a chat as bubbles
  InboxActionViews.swift what a chat does besides reading: its menu, emoji, polls, forwarding, its info, pictures and files
  ChatMediaStore.swift   the photos in chat messages from the Mac, kept in the caches folder
  ChatPictures.swift     the chats' own pictures from the Mac, kept in the caches folder
  DeviceKeyStore.swift   the phone's own signing key per Mac, in the Secure Enclave (docs/COMPANION.md, "Device key")
  LiveActivities.swift   Live Activity tokens for the Mac, the switch, updates while the app is open
  SplitViews.swift       the iPad: the split view at a regular width, where rows open, keyboard shortcuts
  ComposerDrop.swift     dragging pictures, a file, links and text into a composer
  PreviewViews.swift     a session's dev server as in Safari: a web view whose requests go through the Mac (`preview`)
  SuggestionViews.swift  what Nook could do next, above the composer of a session, a chat with Nook and a chat
  WatchBridge.swift      the iPhone's half of the Apple Watch app: sends the watch's requests, leaves it the list
NookWatch/       Nook on the Apple Watch: what needs you, approve or deny, answer, reply and ask Nook by voice, through the
                 iPhone (docs/COMPANION.md, "Apple Watch"); the `NookWatch` scheme builds it alone, and a Debug build
                 with `-NookDemo` (and `-NookDemoShow session|question|conversation|inbox|chat|complications`)
                 shows sample data
NookWatchComplication/  the watch face's complication: how many sessions wait on you (`WatchGlance`)
NookActivity/    widget extension: the Live Activity on the Lock Screen and in the Dynamic Island
Shared/          what the app and the extension share (ActivityKit attributes, how a phase looks)
Core/            the phone's Foundation-only logic, tested on the Mac (PhoneCoreTests): dictation, diagrams, diff positions,
                 the iPad layout, the Agents list by project, drafts (`PhoneDrafts`), a session as Markdown, what a
                 turn changed (`PhoneTurnChanges`), what the watch and the iPhone say to each other (`WatchLink`) and the complication's glance (`WatchGlance`)
```

The wire protocol, ChaCha20-Poly1305 sealing, and SHA-256/HMAC helpers are shared with the macOS app via [`packages/protocol`](../../packages/protocol).

The design is shared too: the app compiles the Mac's theme (`apps/macos/UI/Theme/NookTheme.swift`) and its shared
components (`apps/macos/UI/Shared`: buttons, badges, list parts, agent logos and rows, chat rows and bubbles, your
messages), so both apps look the same; see *Shared with the iPhone* in [`docs/UI-COMPONENTS.md`](../../docs/UI-COMPONENTS.md).
To look at the screens without a Mac, run a Debug build with the launch arguments `-NookDemo` (sample sessions, chats and
a conversation) and optionally `-NookDemoShow agents|session|chats|chat|nookChat|archive|newSession|scheduled|pulls|settings|files|preview|chatMore|transcript`.
