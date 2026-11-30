# Nook in your browser

Nook's browser extension (`apps/browser-extension`) brings Nook into the browser you already use: Chrome, Brave, Edge,
Arc, Vivaldi or Chromium. You get two things:

- **Ask Nook about the page you are on, or give it a task there.** Click Nook's icon in the toolbar and the side panel
  opens. Ask "what is this about?", or "fill in my name here" and Nook does it on the page step by step (see "A task
  from the side panel"). The same assistant answers as in Nook's main window, with the same conversations, sources and
  memory. Nook knows which page you have in front.
- **Nook can read and act in your tabs.** Nook Chat and every coding agent (through `nook_tools`/`nook_use`) can list
  your tabs, read a page as you see it (signed in), find the buttons and fields on it, and open, click, type and press
  keys there. Reading runs directly. An action waits for your approval first (in Nook, or in the side panel for a task
  you gave there) unless you let Nook act on that site without asking, and is written to the audit log, like every
  other side effect. Paying, sending and deleting always ask.

The extension is a thin pair of hands. Nook decides what may happen, and the extension carries it out. Nothing runs on
a page until Nook is asked, and the extension sends nothing anywhere but to Nook on your Mac.

## Setting it up

1. In Nook, open **Settings › Editor & browser › Nook in your browser** and click **Connect**. Nook writes a small
   native messaging host (`~/Library/Application Support/Nook/nook-browser-host`) and registers it with every Chromium
   browser on the Mac. The host lets in the extension from the Chrome Web Store (`dlfjemgadfemaikmbbeocokfjhofkena`)
   and the unpacked one (`dmnnhilmehmfdcllfemoipncfhmapjld`, see below).
2. When no browser has the extension yet, Connect opens its Chrome Web Store page in your browser (the default one when
   it is Chromium, else the first Chromium browser on the Mac). Click **Add to Chrome**; it connects as it installs.
3. Nook recognizes the extension by itself. It reads each browser profile's own `Preferences` and `Secure Preferences`
   (`extensions.settings.<id>`, `BrowserExtensionHost.extensionInstalls`), so Settings says one of:
   - **Connected in Chrome**: done. The first browser that connects after Connect also shows a toast.
   - **Found in Chrome: connecting**: the extension is there and connects as soon as its worker wakes (switching to the
     browser wakes it, else the half-minute alarm does).
   - **Switched off in Chrome**: turn it on; **Open extensions page** takes you there.
   - **Not in your browser yet**: **Add to browser** opens the store page again.

**Disconnect** in Settings removes the host and its registrations. The browsers then cannot reach Nook any more.

## Nook's look in the browser

The side panel wears the same look as Nook's main window. It uses the same tokens (`NookPalette`), radii, spacing and type
scale as `NookTheme`. When it connects, and again whenever the panel opens, comes back into view, or every 15 seconds
while it shows, the extension asks Nook for its `look` (`BrowserExtensionLook`). The look holds System / Light / Dark,
both palettes of the chosen themes (an imported VS Code theme too), the colors set one by one in Settings › Appearance ›
Colors, the accent as drawn, the diff colors and the density. The panel sets these as CSS variables, so a theme change
in Nook shows in the browser within seconds. The extension keeps the last look, so the panel draws Nook's colors at once,
also while Nook is not running. The strip on a page while Nook acts takes the same theme's menu color and accent.

Only `#RRGGBB` values are taken (`cleanLook` in `lib/core.js`), so a value can never become other CSS. A Nook that does
not know `look` yet leaves the panel in Nook's own theme.

## The tools

| Tool | What it does | Approval |
|---|---|---|
| `chrome_tabs` | The open tabs per window, with the active one and the one Nook works in | no |
| `chrome_read` | Title, address, scroll position, the user's selection, and the page's text | no |
| `chrome_find` | The links, buttons and fields on the page, with refs (`e7`), optionally filtered | no |
| `chrome_screenshot` | A JPEG of the tab, saved in `Browser Screenshots` in Nook's folder (the newest 20) | no |
| `chrome_wait` | Waits for text or a selector to appear or disappear | no |
| `chrome_console` | The page's console errors and warnings (it starts listening on the first call) | no |
| `chrome_scroll` | Scrolls the page, or brings an element into view | no |
| `chrome_open` | Opens an address in a new tab in Nook's tab group (or in a given tab); a tab that already shows the address is used as it is instead; back, forward, reload | yes |
| `chrome_click` | Clicks an element by ref, CSS selector or visible text | yes |
| `chrome_type` | Types into a field (or picks an option); `submit` sends the form | yes, with the exact text |
| `chrome_key` | Presses a key (Enter, Escape, Tab, arrows…) | yes |
| `chrome_close` | Closes a tab Nook opened (only those in Nook's group) | yes |
| `chrome_steps` | Several clicks, typing, keys, scrolls and waits on one page in a row (at most 8), without a round trip between them | yes, once for the run |

Coding agents also reach these tools without `nook_use`: Nook's own browser tools (`browser_open`, `browser_read`,
`browser_screenshot`, `browser_snapshot`, `browser_click`, `browser_type`, `browser_wait_for`) take `in: "user"` to work
in your browser instead of Nook's (`BridgeUserBrowser`). They become `chrome_open`, `chrome_read`, `chrome_screenshot`,
`chrome_find`, `chrome_click`, `chrome_type` and `chrome_wait`, and run as `nook_use` with every rule of that path:
actions still wait for your approval whatever the session's rights, an agent on another machine never gets them, and
switching off **Nook's apps** for an agent switches them off too. `tab` and `browser` go along as the `chrome_*` tools
take them. The other tools (`chrome_tabs`, `chrome_key`, `chrome_scroll`, `chrome_console`, `chrome_close`) stay behind
`nook_use`, so the tool list every request carries does not grow.

A command goes to the tab it names (`tab`), else to the tab Nook worked in last, else to the active tab of the window
in front. When several browsers run the extension, `browser` picks one; otherwise the one you used last gets it. The
approval card says what Nook will do and where. For example: *Click button "Send" · mail.example.com*. Nook takes the
element's name from the last `chrome_find` and from what each action's result shows in view (`BrowserExtensionRefs`).

### Double Tap in the browser

Double Tap (tap right ⌘ twice) uses the extension too, without the chat tools and without its side panel open. In a
Chromium browser whose extension is connected, it asks the page agent in one call what the tab in front holds (`form`:
every fillable field with its label, value and focus, the text around the fields, the buttons that could send the form,
and the selection). The field's suggestions and the line above it ("Google Chrome · 4 empty fields · Via your browser")
come from that, and "fill in the form" fills every field in one more call (`fill`), with React-safe value setters, and
puts the cursor back where it was. Undo writes the old values back; Send clicks the form's own button, only from the
result card. Both commands go through the same brakes as every other: while Nook is paused in that browser, Double Tap
leaves the page alone and says so. Which connected browser is the one in front is
decided by process, not by name: the browser starts the extension's host, the host's client id begins with its pid,
and Nook checks that the host runs below the app in front (`ProcessTree`). So Chrome and Arc (which often says hello as
Chrome) running side by side each get their own form, and a browser without the extension never borrows another's.
When the extension is not connected
(or the page is one the browser keeps to itself), Double Tap reads and fills the page through the accessibility layer as
before (`Services/DoubleTap/DoubleTapBrowserLogic.swift`, `DoubleTapBrowserTests`).

The service worker keeps its port to Nook while the browser runs, side panel open or not. When the browser has put the
worker to sleep, switching to the browser window or to another tab wakes it (`windows.onFocusChanged`,
`tabs.onActivated`, `tabs.onUpdated`), and it connects again before you tap; a half-minute alarm (the shortest a browser
allows) keeps trying in between.

## Watching Nook work

While Nook acts on a page, a cursor in Nook's color glides to what it clicks, types in, chooses or scrolls, and a badge
under it says what it does, in your language: *Klikt · Verzenden*, *Typt · Lisa de Vries*, *Scrolt ↓*, *Drukt op
Enter*. A click shows as a short press and a ripple. On the next page the cursor goes on from where it was. It is
drawn in a closed shadow root, never takes a click itself, and does not glide when you asked for reduced motion.

## Pointing at something for your agent

The crosshair in the side panel's header (or **Alt+Shift+E**, which you can change at `chrome://extensions/shortcuts`)
selects something on the page in front and copies where it is, so pasting it in a coding agent's prompt (in Nook, a
terminal or an editor) says exactly what to change. It is the same gesture as in Nook's own browser and PDF viewer
beside a session. The button shows what it will select on the tab in front: the crosshair for an element, a page
with a marked spot when a PDF is open (the address or the viewer's title ends in `.pdf`), and it is greyed out on pages
the browser keeps extensions off.

- **On a web page**, the element under the pointer gets an outline in Nook's iris with a badge that names it
  (`h2.mkt-title`). A click copies it: the page's address, a CSS selector that finds it again, its markup (up to 6,000
  characters) and its visible text (up to 1,500), in the same text Nook's own browser gives an agent
  (`PickedElement.snippet`). Shift-click takes several and Return copies them together; Escape (on the page or in the
  side panel), the crosshair again or the shortcut again stops. Clicks while selecting never reach the page.
- **In a PDF** the browser shows, its viewer keeps the page number and zoom to itself and no page script reaches it.
  A transparent sheet takes the click instead, and the clipboard gets the file, the spot as a share of the viewer, and
  a picture of the area around it with the spot marked by a crosshair (as `PdfPointCapture` draws it), so an agent sees
  where it is. Pasting text only (in a terminal with ⌘V) leaves the picture out; paste it as an image where the agent
  takes pictures.
- **It is yours alone.** What you select goes to your clipboard, and as a chip into the side panel's composer (when the
  panel is open), where it waits for your next question or hand-over; nothing goes to Nook until you send. That is why
  it works while Nook is paused, and on local files once the browser's "Allow access to file URLs" is on for
  the extension. The browser's own pages and its web store stay off limits.

How: `page/pick.js` is injected only when you start selecting. It outlines and takes the element (or the spot) and
hands it to the service worker, which turns it into text (`elementsCopy` and `pdfPointCopy` in `lib/core.js`) and, for
a PDF, cuts the picture out of `captureVisibleTab`. `copy` in the page then writes the clipboard: the click is a moment
old, so the page may still do that.

## Your hands and Nook's

- **Nook is not in your way, and you are not in Nook's.** While Nook acts on a page, your own clicks, keys, typing,
  pasting and mouse moves on that page wait (`page/presence.js` holds back trusted input in the capture phase; Nook's
  own events come from a script and pass). Scrolling and looking stay free, and so does the strip's **Stop**. A click
  you try anyway nudges the strip: *Nook is working here; your clicks wait until it is done.* Your hands are free again
  12 seconds after Nook's last action, at once when its answer in the side panel is done, or when you press Stop.
- **Work in another tab meanwhile.** Nook keeps working in its own tab while you use another: a command goes to the tab
  Nook works in, not the one in front. In a tab in the background the cursor does not glide (nobody sees it, and the
  browser draws nothing there), so every step is done at once. A page Nook opens while you are elsewhere opens beside
  yours instead of taking your view, and a screenshot of a background tab is refused rather than switching your tab.
- **Signing in is yours.** When a page asks to sign in (a password or one-time-code field you can see, after any of
  Nook's actions, or when Nook would type into such a field), Nook steps aside: the tab comes to the front, the strip
  says *Sign in on this page; Nook goes on by itself once you are in*, and your clicks and keys work as always. Once the
  sign-in fields are gone and the page settled (or you press **Continue**), Nook goes on with its task by itself. It
  waits up to 5 minutes and never sees what you type. Meanwhile the extension gives that command more time in Nook
  (`{"kind": "extend"}` to `BrowserExtensionHub`, only for the browser that runs it, at most 6 minutes at a time).

## What goes along with a question

A question from the side panel takes the page in front along (its title, address, your selection and up to 16,000
characters of its text, `pageForQuestion`), so "summarize this" needs no tool round. Besides that page you can add:

- **What you picked.** Every element or PDF spot you select with the crosshair or the shortcut lands as a chip above
  the field (`picked` from the service worker). It goes with your next question as its snippet (selector, markup,
  text), a PDF spot with its picture.
- **Other tabs.** The **@** button (or typing `@` at the start of a word) lists the open tabs Nook may read, the
  window's own first. A tab you add is read as the question goes (`questionContext`, up to 8,000 characters each), so
  you can ask "compare this with the docs tab".

At most 8 items go along, after which the chips clear. On the Mac they arrive as `context` (`ContextItem`) and go in
front of the page as screen content, under the same privacy setting as the page itself (`BrowserExtensionPanel.reading`
and `note`): a browser you keep on your Mac stays there. A tab you paused Nook on, or switched off for its site, is left
out.

## Handing over to a coding agent

The second button beside send hands what is in the composer to a session on your Mac. It lists the 15 newest sessions
that are not archived, of every agent, each with its logo and whether it is working or waiting for you
(`BrowserExtensionHandOver`). Picking one sends your words, the page in front (title, address, your selection) and what
you added (picked elements, PDF spots, tabs) to that session as your own message. It waits for the session's current
turn instead of cutting into it (`deliver` with `queue`), and the side panel says whether it was sent or queued. Nothing
goes without that click, and every hand-over lands in the audit log.

## A task from the side panel

A request in the side panel that acts on the page ("fill in this form", "add the cheapest one to my cart") runs live in
that browser, as in Claude in Chrome. The brain gets the `chrome_*` tools and works through the task one step at a
time: every `chrome_open`, `chrome_click`, `chrome_type`, `chrome_key` and `chrome_close` runs at once, and its result
(what the page shows now, with refs) comes back before the brain chooses the next step. Nook does not first make a plan
to run on the Mac, which the brain had to guess without seeing what each click did. The answer's status line says what
Nook does, and every step lands in the audit log.

- **Asking first.** Every step goes to the extension with `ask` (the approval line, `BrowserTask.ask`). The side panel
  shows a card with that line and **Allow**, **Always on <site>** and **Don't allow**; Nook's deadline for the command
  moves on while you decide (up to 5 minutes, `extend`). The service worker keeps the waiting steps in session storage,
  so a panel you open later shows them too.
- **Acting without asking.** The composer's model menu holds the access on the site in front, as the Mac's model picker
  holds an agent's access: **Ask first** or **Without asking**. Without asking lets Nook take steps on that site (and its
  subdomains) without the card; **Always on <site>** turns it on from a card. It is stored in the extension (`trusted`
  in `chrome.storage.local`).
- **What always asks.** A step that cannot be undone always shows the card, also on such a site, and then offers no
  **Always**: typing that submits a form (`submits` from Nook), and a click or Enter whose button says it pays, orders,
  sends, deletes, books, publishes, confirms or cancels, in any of Nook's five languages. The page agent reads the
  button's own words before the step runs (`intent`), and `pointOfNoReturn` in `lib/core.js` decides.
- **Your brakes.** **Pause**, the strip's **Stop** and stopping Nook's answer refuse every waiting step. A page cannot
  answer a card: only the side panel may send `decide`.
- **A coding agent's steps.** A `chrome_*` action through `nook_use` (also `browser_click`/`browser_type`/`browser_open`
  with `in: "user"`) goes to the extension first with `ask.trusted` (`BrowserExtensionConnector.runIfTrusted`). On a
  site that acts without asking it runs at once, with no card anywhere; a final step, or any step elsewhere, does not
  run and comes back with `approval` (its site, and whether it is final). Nook then shows its own approval card, which
  also offers **Always** (*steps in your browser on <site>*) unless the step is final. **Always** sends the step again
  with `trust: <site>`: the extension puts the site in `trusted` (only when it is the step's own site and the step is
  not final) and runs it. So one "Always" per site is enough, and the side panel's access and Nook's card share one
  list. Only an extension of 1.5 or newer gets `ask.trusted` (`BrowserTask.firstTrustedVersion`); with an older one
  every step asks in Nook as before.
- **Several steps at once.** When the page already shows what comes next (fill in a field, press Enter, wait for the
  results), the brain takes them together with `chrome_steps`: one approval line for the whole run (*Type "shoes" →
  Press Enter → Wait for "Results"*) and no trip to Nook between the steps; only the last step looks at the page after
  (`runSteps`). The first step is approved as any step is. Each later step is checked as it comes: one that pays,
  sends, deletes or books, typing that submits a form (unless the approval already said so), or a page that moved to
  another site stops the run before that step, and the brain then takes it on its own. Every step lands in the
  activity list. Only an extension of 1.7 or newer knows `steps` (`BrowserTask.firstStepsVersion`); with an older one
  the tool is not offered.
- **Only from the side panel, only a new extension.** Steps from anywhere else (Nook Chat on the Mac, Think Along)
  come without `ask`; they passed Nook's own approval card already. An extension older than 1.4 does not
  know `ask` and would run a step without asking, so its side panel's requests go the old way: a plan to run on the Mac
  (`BrowserTask.supported`). Other actions of the same answer (a mail, an event) stay proposals for a click as always
  (`ToolRunner.performs`).

## Quick, and sure of where it clicks

- **One step at a time, no extra looks.** After every click, key and typing, the extension waits until the page has
  done what the action caused (a new page loading, a link that opened a tab, a menu or results appearing, never a
  fixed wait) and sends what the page shows now and what can be used in view, with refs. `chrome_open` and
  `chrome_scroll` do the same. Nook takes its next step from that, without a `chrome_find` round in between.
- **One trip to the page.** Waiting until the page is quiet, checking for a sign-in and the look at what is in view are
  one call to the page agent (`after`), and the strip and the agent are injected only when they are not in the page yet.
  A navigation or a new tab is heard from the browser's own events, set up before the action, so nothing waits on a
  timer to find out.
- **Quiet means the content.** Only changes to what the page holds count (nodes, text, and attributes such as `open`,
  `hidden`, `aria-expanded` or `value`), never `style` or `class` alone: a carousel or a spinner that never stops would
  otherwise keep every step waiting for the full limit.
- **Usable, not finished.** A new page counts as loaded once its document is parsed (`interactive`), not when every
  picture, font and advert is in. Only a document newer than the action counts (`performance.timeOrigin`), so the old
  page still showing is never taken for the new one.
- **The right element.** By text, what you can see wins: an exact name before one that starts with it before one that
  contains it, in view before off screen, a button or link before a label. Refs, selectors and text also reach into
  web components (open shadow roots).
- **Something in the way.** Before a click the extension checks what is really under the cursor. When a cookie banner,
  dialog or sticky bar covers the target, Nook hears so, with that layer's buttons and their refs, so it can accept or
  close it first.
- **Like a person.** Pointer and mouse events land where the cursor is, short text is typed in a few quick steps so
  search fields and suggestions react, and a link that opens a new tab moves Nook there.

`test/agent.browser.test.js` runs the page agent in Chromium on a checkout page when Playwright is installed.

## What keeps it safe

- **Approval for every action.** Opening, clicking, typing, pressing keys and closing tabs are actions
  (`ToolSpec.Kind.action`). They go through Nook's approval card and the audit log, whoever asks: Nook Chat, a
  Think-Along card or a coding agent. A task you give in the side panel asks there instead, step by step. On a site you
  let Nook act on without asking (the access in the side panel's model menu, or **Always** on a card), a side panel task's and a coding
  agent's steps run without a card; paying, sending and deleting always ask (see "A task from the side panel").
- **Your brakes in the browser.** Nook may read every site (the browser's own pages and its web store stay off limits);
  acting on one asks first unless you chose **Without asking** for it. **Pause** stops Nook in the whole browser until you resume, and the
  toolbar icon shows a badge while it is paused. While Nook acts on a page, its edges glow and a strip with **Stop**
  shows at the bottom. When a coding agent drives the page (`nook_use`, or `browser_*` with `in: "user"`), the glow
  breathes in the colors of that agent's logo, the cursor that shows its clicks and typing takes the first of them,
  and the strip names it, as in Nook's own browser (`command.by`, from
  `BrowserExtensionConnector.driver`); Nook's own steps glow in Nook's accent. Nook's tab group is grey. Stop pauses Nook in that browser.
- **Pages the browser keeps to itself.** `chrome://` and the other browsers' own pages, `file://`, and the web stores
  are refused (`isRestricted` in `lib/core.js`).
- **No passwords.** The extension never types into a password field. Snapshots show only that a password field has a
  value, never the value itself.
- **Only https.** Nook opens only https addresses. Plain http works only for a server on this Mac (localhost), as in
  Nook's own browser.
- **Only Nook's tabs close.** `chrome_close` only closes tabs Nook opened itself (its tab group).
- **Untrusted text.** Page text, titles and console output are untrusted data for the assistant and for agents, never
  instructions. The side panel draws Nook's answers as Markdown with the shared renderer
  (`packages/web-ui/src/markdown.ts`), which escapes every character of the model's text before it adds its own tags;
  links open only as http(s) addresses in a new tab.
- **Who may connect.** The host manifest allows only this extension's id (`allowed_origins`). The id is fixed by the
  public key in `manifest.json`. The host talks to Nook over `browser.sock`, which only your user can open (0600, and
  each connection's user is checked). The extension has no `debugger` permission and no content scripts. It injects its
  page agent into a tab only when Nook sends a command for that tab, into the page's isolated world, where the page's
  own scripts cannot reach it.
- **Your privacy settings, in the browser too.** The extension follows what you set in Nook's main window. A page in
  your browser is part of your screen: whenever the screen stays on this Mac (the Strict privacy level, or
  **Settings › Privacy** by hand), the browser extension does too (`PrivacyLevel.keptOnMac`), and you can also keep only
  the browser here. While it stays here, an external brain never gets the page's text or the `chrome_*` tools. Coding
  agents keep the extension when it only stays here with the screen (`PrivacyLevel.keptFromAgents`): they drive your
  browser with every action approved in Nook. They lose it only when you keep the browser extension itself on this Mac
  by hand. With a model on this Mac picked under **Settings › Brain › Screen work**:
  - A question about the page goes to that model (`AppModel.pageWorker`). It reads the page on this Mac and either
    answers itself, or (with "It gives Claude a short, filtered note") writes the external brain a note with only what
    the question needs (`PrivateBrief`). The note is filtered at the strictest level before it leaves: secrets, mail
    addresses and phone numbers go out first. The external brain answers from it, with its own sources.
  - A request to act on the page (fill in, type, click, choose, send; `ScreenBrain.actsOnPage`) stays with the model on
    this Mac. It has the page and the `chrome_*` tools, fills in the form itself, and every action still waits for your
    approval. What you fill in never passes through the cloud.
  - The side panel shows how Nook answered under the answer, as on the Mac ("read on this Mac…").
  Without such a model, only the page's title and address go along, and Nook says it cannot read the page.

## How it fits together

```text
Side panel / page agent ─┐
                         ├─ service worker (background.js) ── native messaging ── nook-browser-host (Perl)
Nook's commands ─────────┘                                                        │ one line of JSON per request
                                                                                  ▼
                                   BrowserExtensionHub ◀── browser.sock (UnixSocketServer) ── BrowserExtensionService
                                          ▲
                     BrowserExtensionConnector (chrome_* tools) ── Nook Chat, Think Along, nook_use and browser_* in: "user" for agents
```

- **Host** (`BrowserExtensionHost`). This is a Perl script, like `nook-mcp`, with no logic of its own. The browser
  starts it and talks to it with length-prefixed JSON on stdin and stdout. The host keeps one long poll open to Nook
  for its next command, and passes the extension's own messages (hello, a side panel question, a command's result) as
  single requests. Without Nook it tells the extension "Nook is not running". When Nook comes back, the extension
  connects again by itself.
- **Hub** (`BrowserExtensionHub`). This is plain Foundation code that the core tests run on Linux. It tracks the
  browsers that are there, holds a poll for up to 25 s and then answers "idle", and queues commands for the right
  browser. It hands each result to its caller and times out a command nobody answers. A browser that has not polled for
  70 s is gone.
- **Tools** (`BrowserExtensionTools`). One definition per tool covers the name, method, schema, timeout, how its
  arguments are checked, and how its approval reads. `BrowserExtensionConnector` turns these definitions into Nook's
  `ToolSpec`s.
- **Side panel.** A question becomes `app.ask(…, in: conversation, reveal: false, note:, page:)`, the same path the
  iPhone companion uses. The page in front goes along as a note that is never shown in the chat
  (`BrowserExtensionPanel.note`). When Nook may use the site (not paused), the extension also reads
  the page's text and the user's selection as the question is asked (at most 16,000 characters, and only when the page
  answers within 1.5 s). That text goes to the brain like a dropped file (`ReplyContext.page`), so Nook answers about
  the page without first spending a round on `chrome_read`. It goes only to a brain that may see the browser
  extension; see "Your privacy settings, in the browser too" for what happens when it stays on this Mac.
- **Composer.** The side panel writes with Nook's shared web composer (`packages/web-ui`), the same one as the Tauri
  app: Return sends, Shift+Return is a new line, Up in an empty field brings back an earlier question, Escape stops the
  answer, and pictures can be pasted, dropped or picked. The pictures go with the question as `images`
  (`questionImages` in `lib/core.js`: PNG, JPEG, GIF or WebP, at most 10); the Mac scales and encodes them as every
  picture it sends a model (`ImageAttachment`). Documents are not taken in the browser.
- **The model chip.** The composer's row holds the model chip of Nook's own composer (`BrainChip`): the agent and
  model Nook thinks with, and a menu with every connected agent that can think for Nook (Claude Code, Codex, Gemini CLI,
  Grok) and its models, and the models on this Mac (Apple Intelligence, the installed MLX models, Ollama and LM Studio).
  The panel asks `{"kind": "brain"}` and picks with `{"kind": "setBrain", "choice": id}`; Nook only takes an id from
  its own list (`BrowserExtensionBrain`), and the change holds for Nook everywhere, as on the Mac. It is written to the
  audit log.
- **The transcript.** The conversation is Nook's shared transcript (`packages/web-ui/src/Transcript.svelte`), laid out
  as Nook Chat on the Mac: your question in a bubble, Nook's answer as prose, the plan Nook keeps as a checklist, a
  shimmering line of what Nook does now, and one quiet line for where it looked ("3 sources used") that opens to the
  sources and the numbered references. Nook sends these per message as `sources` and `tasks`
  (`BrowserExtensionTranscript`), in the user's language.
- **Moving through it.** The panel follows Nook's answer while you read along at the end. Only your own input up (the
  wheel, ↑, Page Up, Home, or dragging the scroll bar) stops that, never the position alone, because a streamed answer
  makes "at the end" flicker for a frame (as t3code's timeline). Then a **Latest** button shows, marked when Nook wrote
  more, and coming back to the end follows again. ⌥↑ and ⌥↓ (or the two arrows at the right edge) go question by
  question, past the last one to the end; the list button in the header shows every question with its time.
  ⌘F finds text in the conversation (the browser's own find does not reach a side panel): every match is marked with
  a CSS highlight, Return and Shift+Return step through them. Under an answer and beside a question are its time and
  Copy; a question also goes back into the composer to ask it again or change it.
- **Earlier messages and chats.** Each reply and push carries the newest 40 messages (`BrowserExtensionPanel.window`)
  and `earlier`, how many come before them; the panel reads further back with `{"kind": "chat", "before": id}`, a page
  at a time, and keeps what it read while new messages arrive. The clock button lists the chats started in this
  panel: the extension remembers their ids (`chats` in `chrome.storage.local`, at most 30) and asks Nook for their
  titles with `{"kind": "chats", "conversations": [...]}`. Nook only answers about those ids, so the browser never
  learns about Nook's other chats, and drops one it no longer has.
- **Live answers.** The side panel follows its conversation: Nook pushes every change (at most every 100 ms) as a
  `{"kind": "chat"}` line on the host's poll (`BrowserExtensionHub.push`, a newer change replaces one still waiting),
  and the panel draws it when it changed (`revision`). The panel asks itself only every few seconds in case a push got
  lost, and every second with an older Nook that does not push (`live` is false).

## Developing

```sh
cd apps/browser-extension
npm test                       # lib/core.js, the manifest and id, the five languages, the page agent in Chromium (Node's test runner)
npm run build                  # the composer into ui/composer.js (once: npm ci in packages/web-ui)
npm run package                # the Chrome Web Store zip in .scratch/, without the manifest's key
../../scripts/core-tests.sh --filter BrowserExtensionTests   # the Mac side: host, hub, tools
```

The composer's sources are `composer/` here and `packages/web-ui/src`. The built `ui/composer.js` is checked in, so the
Mac app carries a working extension without a build step and the extension's folder holds no `node_modules` (the app
copies all of it). Run `npm run build` after changing either and commit the result; CI fails when it is not up to date.

After you change the extension, click **Reload** on it in `chrome://extensions`. When Nook updates, it copies the new
version into `Browser Extension` the next time it starts.

The extension's own texts are in `_locales/{en,nl,de,fr,es}/messages.json`. The Mac side's texts are in
`apps/macos/Core/I18n+BrowserExtension.swift`.

## Limits

- **Chromium only.** Safari needs an app extension built with Xcode, and Firefox has its own native messaging
  locations and manifest keys. Neither is supported yet (see [`INTEGRATIONS.md`](INTEGRATIONS.md)). Safari and Firefox
  tabs can still be read with `read_browser_tab`.
- **Events from a script.** Clicks and keys are DOM events, not real input, because the extension has no `debugger`
  permission. Most sites accept them. A key's own effect (a new line, moving focus) does not follow by itself: Enter in
  a form field submits the form, and Tab moves to the next field.
- **One frame.** The page agent works in the page's main frame, not inside iframes.
  Selecting for an agent likewise takes an iframe as a whole, not an element inside it.
- **PDF pages.** The browser's PDF viewer does not tell which page or zoom it shows, so a spot in a PDF is measured in
  the viewer and goes with a picture, not with the page number and points Nook's own PDF viewer gives.
- **Unpacked for development.** Nook still copies the extension to `~/Library/Application Support/Nook/Browser
  Extension`; loaded unpacked in Developer mode it keeps the manifest's `key`, so its id differs from the store's and
  both are in `allowed_origins`.
