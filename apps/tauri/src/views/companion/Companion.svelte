<script lang="ts">
  // The phone side of the companion, laid out as Nook Companion on the iPhone (`RootView`): the computer's three tabs
  // along the bottom (Nook, Agents and Chats, each with what waits there and keeping where it was), Nook's orb for the
  // computer's menu and the gear for Settings in every tab's header. What you open (a session, a chat with Nook, a chat,
  // pull requests, Settings) is pushed on the tab you are in, so Back, also Android's, leads where you came from
  // (`companion-nav.ts`); a tap on the open tab goes back to its list, and on its list back to the top. The lists stay
  // as they were while something is open over them or another tab shows. Only what the computer lists (`features`) and
  // allows this phone (`scopes`) shows. On Android, a paired phone opens straight into this (`standalone`); Nook on the
  // phone itself is a tap away in Settings.
  import { untrack } from "svelte";
  import {
    companion, computerChoices, computerIcon, computerStatus, fallbackComputerName, has, isChat, may, needingYou, tabsFor, unreadChats, Feature,
    installUpdateNotice, parseCompanionLink, parseNotificationAction, widgetData, type UsageAccount, routeWords, shortcutSessions, type NotificationAction, type ChatDigest, type ClientView, type CompanionTab, type InboxChatDigest, type SessionDigest,
  } from "../../lib/companion";
  import { onBack } from "../../lib/mobile";
  import { tr } from "../../lib/i18n.svelte";
  import { setLocal, shell } from "../../lib/companion-shell.svelte";
  import "./ui/phone.css";
  import Pairing from "./Pairing.svelte";
  import HomeTab from "./HomeTab.svelte";
  import AgentsTab from "./AgentsTab.svelte";
  import ChatsTab from "./ChatsTab.svelte";
  import SessionDetail from "./SessionDetail.svelte";
  import NewSession from "./NewSession.svelte";
  import NookChat from "./NookChat.svelte";
  import InboxChat from "./InboxChat.svelte";
  import SettingsSheet from "./SettingsSheet.svelte";
  import PullRequests from "./PullRequests.svelte";
  import ShareSheet from "./ShareSheet.svelte";
  import TabBar from "../../components/ui/TabBar.svelte";
  import Menu, { type MenuItem } from "../../components/ui/Menu.svelte";
  import Sheet from "../../components/ui/Sheet.svelte";
  import NookMark from "./ui/NookMark.svelte";
  import { parsePromptLink, type PromptLink } from "../../lib/prompt-link";
  import { looksLikePairingLink } from "../../lib/companion";
  import { activeMac, cacheFor, forgetCache, recordConversations, recordInbox, recordSessions, saveSoon } from "../../lib/companion-cache";
  import { emptyStacks, only, openSession, pacer, pop, push, reselect, top, type Screen, type Stacks } from "../../lib/companion-nav";

  let { standalone = false }: { standalone?: boolean } = $props();

  let view = $state<ClientView | null>(null);
  let tab = $state<CompanionTab>("home");
  // Each tab keeps its own back stack: what was opened there, in order, above its list.
  let stacks = $state<Stacks>(emptyStacks());
  const screen = $derived(top(stacks, tab));
  // The tabs shown once stay on the page (hidden while another shows), so each keeps its scroll, search and filters.
  let visited = $state<Record<CompanionTab, boolean>>({ home: false, agents: false, chats: false });
  $effect(() => { if (!visited[tab]) visited[tab] = true; });
  const panes: Partial<Record<CompanionTab, HTMLDivElement>> = {};
  let sheet = $state<null | { kind: "new"; task?: string; link?: PromptLink }>(null);
  let macMenu = $state<DOMRect | null>(null);
  /** The quick switcher under the tab title, opened at the line that was tapped. */
  let computerMenu = $state<DOMRect | null>(null);
  // Pairing another computer shows the pairing screen; the paired ones stay.
  let adding = $state(false);
  // A tablet, or a phone on its side with room (the iPad's split view): the list beside what you opened.
  let width = $state(typeof window !== "undefined" ? window.innerWidth : 400);
  const wide = $derived(width >= 900);
  let inbox = $state<InboxChatDigest[]>([]);
  let inboxMessage = $state<string | undefined>(undefined);
  let conversations = $state<ChatDigest[]>([]);
  // How many of Nook's conversations wait in the archive (`nookChats`).
  let nookArchived = $state(0);

  $effect(() => {
    companion.client().then(took);
    companion.refresh().then(took);
    const un = companion.onClient(took);
    // Live updates of the lists the tabs count: the Chats tab's inbox and Nook's conversations.
    const live = companion.onLive((r) => {
      if (r.inbox) inbox = r.inbox;
      if (r.conversations) conversations = r.conversations;
      if (r.conversationsArchived !== undefined) nookArchived = r.conversationsArchived;
    });
    const visible = () => companion.visible(document.visibilityState === "visible");
    document.addEventListener("visibilitychange", visible);
    visible();
    return () => {
      un.then((f) => f());
      live.then((f) => f());
      document.removeEventListener("visibilitychange", visible);
    };
  });

  const paired = $derived(!!view && (view.phase === "connected" || view.phase === "offline"));
  $effect(() => {
    if (view) shell.paired = paired;
  });
  const tabs = $derived(tabsFor(view));
  const showInbox = $derived(has(view, Feature.inbox) && may(view, "chats"));
  const showNook = $derived(has(view, Feature.chat) && may(view, "nookChat"));
  const connected = $derived(view?.phase === "connected");

  // A tab the computer stopped allowing falls back to Agents.
  $effect(() => {
    if (view && !tabs.includes(tab)) tab = "agents";
  });

  // The inbox and Nook's conversations, for the counts on the tabs: on connecting and every 20 seconds unless they follow
  // live. Coming back from a chat asks again only once those 20 seconds have passed (`pacer`), as the iPhone's `LoadPacer`.
  const LISTS_EVERY = 20_000;
  async function loadLists() {
    if (!connected) return;
    pacer.mark("lists");
    if (showInbox) {
      // With `chatActions` the list also holds the apps' status updates and channels, as the Mac's per-app tabs do.
      const r = await companion.call({ op: "inbox", allow: has(view, Feature.chatActions) || undefined });
      if (r.response?.inbox) inbox = r.response.inbox;
      inboxMessage = r.response?.message;
    }
    if (showNook) {
      const r = await companion.call({ op: "chats" });
      if (r.response?.conversations) conversations = r.response.conversations;
      if (r.response?.conversationsArchived !== undefined) nookArchived = r.response.conversationsArchived;
    }
  }
  $effect(() => {
    if (!connected || (!showInbox && !showNook)) return;
    untrack(loadLists);
    const timer = setInterval(() => document.visibilityState === "visible" && !has(view, Feature.liveChats) && loadLists(), LISTS_EVERY);
    return () => clearInterval(timer);
  });
  /** The lists once they are due again: back from a chat, the read state shows without asking for all of it at once. */
  const loadListsIfDue = () => void pacer.run("lists", LISTS_EVERY, inbox.length > 0 || conversations.length > 0, loadLists);

  // A nook:// link: a pairing code pairs (when nothing is paired yet), a prompt link opens New session filled in. It
  // never starts by itself.
  $effect(() => {
    const url = shell.link;
    if (!url || !view) return;
    if (looksLikePairingLink(url)) {
      shell.link = null;
      if (!paired) untrack(() => companion.pair(url, view?.deviceName ?? "").then(took));
      return;
    }
    const shortcut = parseCompanionLink(url);
    if (shortcut) {
      shell.link = null;
      if (!paired) return;
      untrack(async () => {
        if (shortcut.kind === "new") sheet = { kind: "new" };
        else if (shortcut.kind === "ask") showOnly("home", { kind: "nook", id: null });
        else if (shortcut.kind === "chats") { tab = "chats"; stacks.chats = []; }
        else if (shortcut.kind === "agents") { tab = "agents"; stacks.agents = []; }
        else {
          if (shortcut.mac && view?.macs?.some((m) => m.id === shortcut.mac && !m.active)) await switchTo(shortcut.mac);
          showOnly("agents", { kind: "session", id: shortcut.id });
        }
      });
      return;
    }
    const link = parsePromptLink(url);
    shell.link = null;
    if (!link) return void took({ ...view, notice: tr("Deze link kan Nook niet openen.", "Nook cannot open this link.") });
    if (paired) untrack(() => (sheet = { kind: "new", task: link.text, link }));
  });

  // The sessions that need you most, as shortcuts on the app's icon (as the iPhone's quick actions).
  const shortcutJson = $derived(view && paired ? JSON.stringify(shortcutSessions(view.sessions, view.macs?.find((m) => m.active)?.id)) : "[]");
  $effect(() => {
    window.NookAndroid?.setShortcuts?.(shortcutJson);
  });

  // The home screen widgets: written whenever the sessions or the limits change.
  let accounts = $state<UsageAccount[]>([]);
  let lastWidget = "";
  $effect(() => {
    if (!view || !paired || !window.NookAndroid?.setWidgetData) return;
    const data = widgetData(view.sessions, accounts, view.macs?.find((m) => m.active)?.id);
    const key = JSON.stringify({ ...data, updatedAt: 0 });
    // Unchanged lists still say the app heard from the Mac, at most every ten minutes.
    if (key === lastWidget && Date.now() - lastWidgetAt < 600_000) return;
    lastWidget = key;
    lastWidgetAt = Date.now();
    window.NookAndroid.setWidgetData(JSON.stringify(data));
  });
  let lastWidgetAt = 0;
  // The limits for the widget, from the Mac's usage, at most every ten minutes (as the iPhone's usage widget).
  $effect(() => {
    if (!connected || !has(view, Feature.usage) || !may(view, "read") || !window.NookAndroid?.setWidgetData) return;
    const load = () => untrack(async () => {
      const r = await companion.call({ op: "usage", item: "today" });
      const usage = (r.response as { usage?: { accounts: UsageAccount[] } } | null)?.usage;
      if (usage) accounts = usage.accounts;
    });
    load();
    const timer = setInterval(() => document.visibilityState === "visible" && load(), 600_000);
    return () => clearInterval(timer);
  });

  // Push notifications (Android, `NookPush.kt`): the notification service gets each paired computer's push key, and
  // every computer gets this phone's token. Both again when the pairings or the token change.
  const macKey = $derived((view?.macs ?? []).map((m) => m.id).join(","));
  $effect(() => {
    void macKey;
    const bridge = window.NookAndroid;
    if (!bridge?.setPushKeys || !paired) return;
    untrack(async () => {
      bridge.setPushKeys?.(JSON.stringify(await companion.pushKeys()));
      const token = bridge.pushToken?.();
      if (token) await companion.registerPush(token);
    });
  });
  $effect(() => {
    const changed = async () => {
      const token = window.NookAndroid?.pushToken?.();
      if (token) await companion.registerPush(token);
    };
    window.addEventListener("nook-push-token", changed);
    return () => window.removeEventListener("nook-push-token", changed);
  });

  // A tap on a notification, or one of its buttons: that computer becomes active, then the action runs and its session opens.
  async function onNotification(a: NotificationAction) {
    if (view?.macs?.some((m) => m.id === a.mac && !m.active)) await switchTo(a.mac);
    if (a.action === "allow" || a.action === "deny") {
      if (a.item) took(await companion.decide(a.session, a.item, a.action === "allow"));
    } else if (a.action === "reply" && a.text?.trim()) {
      const r = await companion.call({ op: "send", session: a.session, text: a.text.trim() });
      took(r.view);
    }
    // On the Agents tab with its list behind it, wherever you were.
    showOnly("agents", { kind: "session", id: a.session });
  }
  $effect(() => {
    const take = () => {
      const a = parseNotificationAction(window.NookAndroid?.takeNotification?.());
      if (a && view && paired) untrack(() => onNotification(a));
    };
    if (view && paired) take();
    window.addEventListener("nook-notification", take);
    return () => window.removeEventListener("nook-notification", take);
  });

  // Text another app shared with Nook waits here until you say where it goes.
  const shared = $derived(shell.shared);

  // The back button: a menu, a sheet (they take it first), then one step back on the tab's stack.
  $effect(() => onBack(() => {
    if (macMenu) return (macMenu = null), true;
    if (computerMenu) return (computerMenu = null), true;
    if (stacks[tab].length) return back(), true;
    return false;
  }));

  async function act(f: () => Promise<ClientView>) {
    took(await f());
  }
  function took(v: ClientView) {
    view = withCache({ ...v, deviceName: v.deviceName ?? view?.deviceName });
  }

  // What the phone saw last of the active computer (`companion-cache.ts`): a list it answers is kept, and while it
  // cannot be reached the kept list shows, with when it was answered ("Last updated"), so nothing looks live.
  function withCache(v: ClientView): ClientView {
    const mac = activeMac(v);
    const cache = cacheFor(mac);
    if (!cache) return v;
    if (v.phase === "connected") {
      if (recordSessions(cache, v.sessions, Date.now() / 1000)) saveSoon(mac);
      return { ...v, updatedAt: cache.saved };
    }
    if (v.phase === "offline") return { ...v, sessions: v.sessions.length ? v.sessions : cache.sessions, updatedAt: cache.saved || undefined };
    return v;
  }

  // Nook's chats and the Chats tab as the phone saw them last: shown at once for the active computer, kept while it answers.
  const macId = $derived(activeMac(view));
  $effect(() => {
    const cache = cacheFor(macId);
    if (!cache) return;
    untrack(() => {
      if (!inbox.length) inbox = cache.inbox;
      if (!conversations.length) conversations = cache.conversations;
    });
  });
  $effect(() => {
    const cache = cacheFor(macId);
    if (!cache || !connected) return;
    const chats = recordInbox(cache, inbox);
    const nook = recordConversations(cache, conversations);
    if (chats || nook) saveSoon(macId);
  });
  // A computer that is no longer paired takes what was kept of it along.
  let pairedMacs: string[] | null = null;
  $effect(() => {
    const ids = view?.macs?.map((m) => m.id);
    if (!ids) return;
    for (const gone of (pairedMacs ?? []).filter((id) => !ids.includes(id))) forgetCache(gone);
    pairedMacs = ids;
  });

  // A notice the computer sent shows as the iPhone's alert, with OK.
  function clearNotice() {
    companion.clearNotice();
    if (view) view.notice = null;
  }

  /** Installs the computer's update from here when this phone may operate there; else opens its update panel. */
  const installsUpdate = $derived(has(view, Feature.installUpdate) && may(view, "operate"));
  async function updateComputer() {
    if (!installsUpdate) return requestUpdate();
    const r = await companion.call({ op: "installUpdate" });
    if (!r.response) return took(r.view);
    took({ ...r.view, notice: installUpdateNotice(r.response.message) });
  }

  /** Opens Nook's update panel on the Mac; installing stays a click there. */
  async function requestUpdate() {
    const r = await companion.call({ op: "requestUpdate" });
    if (!r.response) return took(r.view);
    const said = r.response.message === "available" ? tr("De update staat klaar op je Mac.", "The update is waiting on your Mac.")
      : r.response.message === "none" ? tr("Nook op je Mac is bijgewerkt.", "Nook on your Mac is up to date.")
      : tr("Je Mac kan nu niet naar updates kijken.", "Your Mac cannot look for updates right now.");
    took({ ...r.view, notice: said });
  }

  /** Pushes a screen on `where` (a row on that tab's list), so Back returns to it. */
  function pushOn(where: CompanionTab, next: Screen) {
    stacks = push(stacks, where, next);
    tab = where;
  }
  /** Pushes a screen on the tab you are in, so Back returns here. */
  function pushHere(next: Screen) {
    pushOn(tab, next);
  }
  /** What tells one pushed screen from another, so a new one is drawn fresh. */
  function screenKey(s: Screen): string {
    switch (s.kind) {
      case "session": case "chat": return `${s.kind}:${s.id}`;
      case "nook": return `nook:${s.id ?? ""}:${s.ask ?? ""}`;
      case "pulls": return `pulls:${s.session ?? ""}`;
      case "settings": return "settings";
    }
  }
  /** Shows `where` with `next` open and its list behind it (a notification, a shortcut, a shared text). */
  function showOnly(where: CompanionTab, next: Screen) {
    stacks = only(stacks, where, next);
    tab = where;
  }
  /** A session, so that Back leads where you came from (`openSession`). */
  function openSessionHere(id: string, digest?: SessionDigest) {
    const r = openSession(stacks, tab, { kind: "session", id, digest });
    stacks = r.stacks;
    tab = r.tab;
  }
  /** One step back on the open tab; a list that shows again asks the computer only once it is due. */
  function back() {
    const leaving = stacks[tab][stacks[tab].length - 1];
    stacks = pop(stacks, tab);
    if (leaving?.kind === "chat" || leaving?.kind === "nook") loadListsIfDue();
  }
  /** A tap on a tab: another tab shows as it was left; the open one goes back to its list, or on its list to the top. */
  function pickTab(t: CompanionTab) {
    if (t !== tab) return void (tab = t);
    const r = reselect(stacks, t);
    stacks = r.stacks;
    if (r.scrollTop) panes[t]?.querySelector(".scroll")?.scrollTo({ top: 0, behavior: "smooth" });
  }

  const counts = $derived<Record<CompanionTab, number>>({
    home: conversations.filter((c) => c.waiting).length,
    agents: needingYou(view?.sessions ?? []),
    chats: unreadChats(inbox),
  });
  const tabIcons: Record<CompanionTab, string> = { home: "sparkles", agents: "terminal", chats: "messages-square" };
  const tabLabels: Record<CompanionTab, string> = { home: "Nook", agents: "Agents", chats: "Chats" };
  const barTabs = $derived(tabs.map((t) => ({ id: t, icon: tabIcons[t], label: tabLabels[t], count: counts[t] })));

  /** Every paired computer, checked on the active one, with its icon (a Mac or a PC), whether it is live or can be
   * reached, and what waits there: the quick switcher under the title and the top of the orb's menu read the same. */
  const computerItems = $derived<MenuItem[]>(view ? computerChoices(view).map((c) => ({
    label: c.name, icon: computerIcon(c.platform), checked: c.active, detail: computerStatus(c) || undefined,
    onselect: c.active ? undefined : () => switchTo(c.id),
  })) : []);
  const pairAnother = $derived<MenuItem>({ label: tr("Koppel nog een computer", "Pair another computer"), icon: "plus", onselect: () => (adding = true) });
  const computerSections = $derived<MenuItem[][]>([
    computerItems,
    [{ label: tr("Controleer de verbinding", "Check the connection"), icon: "stethoscope", onselect: openSettings }, pairAnother],
  ]);

  const macSections = $derived.by<MenuItem[][]>(() => {
    if (!view) return [];
    const route = view.phase === "connected" ? routeWords(view.route) : null;
    const macs = view.macs ?? [];
    const active = macs.find((m) => m.active);
    return [
      ...(macs.length > 1 ? [computerItems] : []),
      [
        ...(macs.length > 1 ? [] : [{ label: view.macName || fallbackComputerName(active?.platform, true), icon: computerIcon(active?.platform) }]),
        ...(route ? [{ label: route.text, icon: route.icon }] : []),
        { label: tr("Controleer de verbinding", "Check the connection"), icon: "stethoscope", onselect: openSettings },
      ],
      installsUpdate ? [{ label: tr("Werk Nook op je computer bij", "Update Nook on your computer"), icon: "circle-arrow-down", onselect: updateComputer }]
        : has(view, Feature.requestUpdate) ? [{ label: tr("Toon de update op je Mac", "Show the update on your Mac"), icon: "circle-arrow-down", onselect: requestUpdate }] : [],
      [
        pairAnother,
        { label: tr("Ontkoppel van deze computer", "Unpair from this computer"), destructive: true, onselect: () => act(async () => companion.unpair()) },
      ],
    ];
  });

  /** Settings, pushed on the tab you are in with Back to return (the iPhone's push, no longer a sheet). */
  function openSettings() {
    pushHere({ kind: "settings" });
  }

  /** Makes another paired computer active; its tabs start at their lists. */
  async function switchTo(id: string) {
    stacks = emptyStacks();
    pacer.reset();
    inbox = [];
    conversations = [];
    took(await companion.switchTo(id));
    took(await companion.refresh());
    loadLists();
  }
</script>

<div class="companion phone" class:standalone>
  {#if !view}
    <div class="launch"></div>
  {:else if !paired || adding}
    <Pairing {view} adding={paired} oncancel={() => (adding = false)} onchange={(v) => { took(v); if (adding && v.phase === "connected") { adding = false; stacks = emptyStacks(); loadLists(); } }} />
  {:else}
    <div class="page" class:split={wide}>
      <!-- Every tab shown once stays here, the open one on top: switching tabs or coming Back finds it as it was. -->
      <div class="list" class:covered={!wide && !!screen}>
        {#key macId}
          {#each tabs as t (t)}
            {#if visited[t] || t === tab}
              <div class="pane" class:away={t !== tab} bind:this={panes[t]}>{@render list(t)}</div>
            {/if}
          {/each}
        {/key}
      </div>
      {#if screen}
        {@const depth = stacks[tab].length}
        <div class="detail">
          {#key `${tab}:${depth}:${screenKey(screen)}`}{@render detail(screen)}{/key}
        </div>
      {:else if wide}
        <div class="detail">
          <div class="placeholder"><NookMark size={44} /><p>{tab === "chats" ? tr("Kies een chat", "Choose a chat") : tab === "home" ? tr("Vraag Nook iets, of kies een gesprek", "Ask Nook something, or choose a chat") : tr("Kies een sessie", "Choose a session")}</p></div>
        </div>
      {/if}
    </div>
    {#if tabs.length > 1}
      <div class="tabbar"><TabBar tabs={barTabs} {tab} onpick={pickTab} /></div>
    {/if}
  {/if}

  {#if sheet && view}
    <Sheet onclose={() => (sheet = null)}>
      <NewSession {view} task={sheet.task} link={sheet.link} onback={() => (sheet = null)} {took} onstarted={(id) => { sheet = null; if (id) openSessionHere(id); }} />
    </Sheet>
  {/if}

  {#if shared && view && paired}
    <Sheet onclose={() => (shell.shared = null)}>
      <ShareSheet {view} text={shared} onclose={() => (shell.shared = null)}
        onnew={(task) => { shell.shared = null; sheet = { kind: "new", task }; }}
        onnook={(text) => { shell.shared = null; showOnly("home", { kind: "nook", id: null, ask: text }); }}
        onsession={(id) => { shell.shared = null; openSessionHere(id); }} {took} />
    </Sheet>
  {/if}

  {#if macMenu}<Menu sections={macSections} anchor={macMenu} onclose={() => (macMenu = null)} />{/if}
  {#if computerMenu}<Menu sections={computerSections} anchor={computerMenu} onclose={() => (computerMenu = null)} />{/if}

  {#if view?.notice}
    <div class="alert-scrim">
      <div class="alert" role="alertdialog">
        <p>{view.notice}</p>
        <button onclick={clearNotice}>OK</button>
      </div>
    </div>
  {/if}
</div>

{#snippet detail(screen: Screen)}
  {#if !view}{""}
  {:else if screen.kind === "session"}
    <SessionDetail {view} id={screen.id} fallback={screen.digest} onback={back} onopen={(next) => openSessionHere(next)} onpulls={(session) => pushHere({ kind: "pulls", session })} {act} {took} />
  {:else if screen.kind === "nook"}
    <NookChat {view} id={screen.id} ask={screen.ask} onback={back} {took} />
  {:else if screen.kind === "chat"}
    {@const id = screen.id}
    <InboxChat {view} {id} chat={inbox.find((c) => c.id === id) ?? null} chats={inbox} onback={back} {took} />
  {:else if screen.kind === "pulls"}
    <PullRequests {view} session={screen.session} pushed {took} onclose={back} onstarted={(id) => openSessionHere(id)} />
  {:else if screen.kind === "settings"}
    <SettingsSheet {view} {took} pushed onswitch={(id) => switchTo(id)} onadd={() => { back(); adding = true; }} onclose={back} onlocal={standalone ? () => { back(); setLocal(true); } : undefined} />
  {/if}
{/snippet}

{#snippet list(t: CompanionTab)}
  {#if !view}{""}
  {:else if t === "home"}
    <HomeTab {view} inbox={inbox.filter(isChat)} {conversations} archived={nookArchived} {took} onrefresh={loadLists} onorb={(r) => (macMenu = r)} oncomputers={(r) => (computerMenu = r)} ongear={openSettings}
      onsession={(id) => pushOn("home", { kind: "session", id })}
      onchat={(id) => pushOn("home", { kind: "chat", id })}
      onnook={(id, ask) => pushOn("home", { kind: "nook", id, ask })}
      ontab={(next) => (tab = next)} />
  {:else if t === "chats"}
    <ChatsTab {view} {inbox} message={inboxMessage} onorb={(r) => (macMenu = r)} oncomputers={(r) => (computerMenu = r)} ongear={openSettings} onopen={(id) => pushOn("chats", { kind: "chat", id })} {took} onrefresh={loadLists} />
  {:else}
    <AgentsTab {view} {act} {took} onelsewhere={async (mac, id, digest) => { await switchTo(mac); showOnly("agents", { kind: "session", id, digest }); }} onorb={(r) => (macMenu = r)} oncomputers={(r) => (computerMenu = r)} ongear={openSettings}
      onopen={(id, digest) => pushOn("agents", { kind: "session", id, digest })} onnew={() => (sheet = { kind: "new" })} onpulls={() => pushOn("agents", { kind: "pulls" })} />
  {/if}
{/snippet}

<svelte:window bind:innerWidth={width} />

<style>
  .page.split { flex-direction: row; }
  .list { flex: 1; min-height: 0; min-width: 0; display: flex; flex-direction: column; position: relative; }
  /* A hidden list keeps its layout, and so its scroll, until it shows again. */
  .list.covered { position: absolute; inset: 0; visibility: hidden; pointer-events: none; }
  .pane { position: absolute; inset: 0; display: flex; flex-direction: column; min-height: 0; }
  .pane.away { visibility: hidden; pointer-events: none; }
  .split .list { flex: none; width: min(400px, 42%); border-right: 0.5px solid var(--hairline); }
  .detail { flex: 1; min-width: 0; min-height: 0; display: flex; flex-direction: column; }
  .placeholder { flex: 1; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 12px; color: var(--text3); font: var(--pt-body); }
  .placeholder p { margin: 0; }
  .companion { height: 100%; display: flex; flex-direction: column; min-height: 0; position: relative; }
  .launch { flex: 1; background: var(--canvas); }
  .page { flex: 1; min-height: 0; display: flex; flex-direction: column; position: relative; }
  :global(html.keyboard-open) .tabbar { display: none; }
  .alert-scrim { position: fixed; inset: 0; z-index: 60; background: rgba(0, 0, 0, 0.45); display: flex; align-items: center; justify-content: center; padding: 24px; }
  .alert { width: 270px; background: rgba(37, 37, 37, 0.96); backdrop-filter: blur(30px); border-radius: 14px; overflow: hidden; text-align: center; }
  .alert p { margin: 0; padding: 20px 16px; font: var(--pt-control); color: var(--paper); }
  .alert button { width: 100%; height: 44px; border-top: 0.5px solid rgba(255, 255, 255, 0.12) !important; color: var(--blue) !important; font: 600 17px var(--font) !important; }
</style>
