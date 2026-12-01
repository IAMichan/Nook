<script lang="ts">
  // The Chats tab of the iPhone app (`InboxListView`): every chat app on the computer in one list, newest first, with a
  // search and All / Unread once there are more than eight. Every app's chats read as Nook's rows, with the app's badge on the face.
  // A computer with `chatActions` gives the Mac's Chats tab instead: the list grouped Pinned / Today / Yesterday / This
  // week / This month / Earlier, filters by read state and app (with an app's Status and Channels), a search on the
  // computer, and a menu per chat with what its app takes.
  // A chat swipes as in Messages and Mail (the iPhone's `swipeActions`): to the right to mark it read or unread, to the
  // left for More (every action, as touch and hold), Pin in Nook and, where its app takes it, Archive, which a full swipe
  // to the left runs. The whole row is one tap target.
  import {
    abilities, chatApps, chatKinds, chatTime, companion, filterChats, filterInbox, groupChats, groupTitle, has, kindTitle, readState, typingText, Feature,
    type ClientView, type InboxChatDigest, type ReadState,
  } from "../../lib/companion";
  import { act, chatMenu, type ChatConfirm } from "./chat-actions";
  import Dialog from "../../components/ui/Dialog.svelte";
  import Ico from "../../components/ui/Ico.svelte";
  import { tr } from "../../lib/i18n.svelte";
  import PanelHeader from "./ui/PanelHeader.svelte";
  import ConnectionLine from "./ui/ConnectionLine.svelte";
  import SearchField from "../../components/ui/SearchField.svelte";
  import InboxAvatar from "./ui/InboxAvatar.svelte";
  import TicksMark from "./ui/TicksMark.svelte";
  import EmptyState from "../../components/ui/EmptyState.svelte";
  import Banner from "../../components/ui/Banner.svelte";
  import Menu, { type MenuItem } from "../../components/ui/Menu.svelte";
  import { fetchPictures } from "../../lib/avatars.svelte";
  import { haptic } from "../../lib/haptics";
  import { SWIPE_BUTTON, swipeAxis, swipeOffset, swipeRelease } from "../../lib/companion-nav";

  let { view, inbox, message, onorb, oncomputers, ongear, onopen, took, onrefresh }: {
    view: ClientView; inbox: InboxChatDigest[]; message?: string; onorb: (r: DOMRect) => void; oncomputers?: (r: DOMRect) => void; ongear: () => void;
    onopen: (id: string) => void; took: (v: ClientView) => void; onrefresh: () => void;
  } = $props();
  let query = $state("");
  let unreadOnly = $state(false);
  let header = $state<HTMLDivElement | null>(null);
  let menu = $state<{ chat: InboxChatDigest; anchor: DOMRect } | null>(null);
  const rich = $derived(has(view, Feature.chatActions));
  let read = $state<ReadState | null>(null);
  let app = $state<string | null>(null);
  let kind = $state("chats");
  let found = $state<InboxChatDigest[] | null>(null);
  let searching = $state(false);
  let confirming = $state<ChatConfirm | null>(null);
  const apps = $derived(chatApps(inbox));
  const kinds = $derived(chatKinds(inbox, app));
  $effect(() => { if (!kinds.includes(kind)) kind = "chats"; });
  const chats = $derived(rich ? filterChats(inbox, { read, app, kind }) : filterInbox(inbox, query, unreadOnly));
  const groups = $derived(groupChats(chats));
  const counts = $derived({
    unread: filterChats(inbox, { app, kind, read: "unread" }).length,
    readInNook: filterChats(inbox, { app, kind, read: "readInNook" }).length,
  });
  // The search on the computer (`inboxSearch`): its names, people and messages, a moment after you stop typing.
  $effect(() => {
    const words = query.trim();
    if (!rich || words.length < 2) { found = null; searching = false; return; }
    searching = true;
    const timer = setTimeout(async () => {
      const r = await companion.call({ op: "inboxSearch", text: words });
      if (query.trim() !== words) return;
      searching = false;
      found = r.response?.inboxFound ?? [];
      if (!r.response) took(r.view);
    }, 300);
    return () => clearTimeout(timer);
  });
  async function run(chat: InboxChatDigest, action: Parameters<typeof act>[1]) {
    const r = await act(chat.id, action);
    took(r.view);
    onrefresh();
  }
  const emptyRead = $derived(
    read === "unread" ? tr("Niets ongelezen.", "Nothing unread.")
    : read === "readInNook" ? tr("Geen chat is alleen in Nook gelezen.", "No chat is read only in Nook.")
    : read === "read" ? tr("Nog geen chat is overal gelezen.", "No chat is read everywhere yet.")
    : tr("Geen chat gevonden.", "No chat matches."),
  );
  $effect(() => { void fetchPictures(view, inbox); });
  const unreadCount = $derived(inbox.filter((c) => c.unread > 0).length);
  let press: ReturnType<typeof setTimeout> | undefined;
  let held = false;

  function down(e: PointerEvent, chat: InboxChatDigest) {
    held = false;
    // A tap while another row has its buttons open only closes them, as in Messages.
    swiped = !!openRow && openRow !== chat.id;
    if (swiped) openRow = null;
    drag = { id: chat.id, x0: e.clientX, y0: e.clientY, dx: 0, axis: "pending" };
    const el = e.currentTarget as HTMLElement;
    press = setTimeout(() => { held = true; drag = null; menu = { chat, anchor: el.getBoundingClientRect() }; }, 450);
  }
  const up = () => clearTimeout(press);

  // Swiping: a sideways drag past a few points moves the row (`swipeAxis`); one up or down leaves it to the list's
  // scroll, which `touch-action: pan-y` keeps with the browser.
  let drag = $state<{ id: string; x0: number; y0: number; dx: number; axis: "pending" | "horizontal" | "vertical" } | null>(null);
  /** The row whose buttons on the right are open. */
  let openRow = $state<string | null>(null);
  /** The tap that ends a swipe (or closes another row's buttons) does not open the chat. */
  let swiped = false;
  type Swipe = { label: string; icon: string; tone: string; run: () => void };
  /** To the right: read or unread (on a Mac with `chatActions` in Nook, as the menu's first row). */
  function readSwipe(chat: InboxChatDigest): Swipe {
    const read = rich ? chat.unread > 0 : chat.unread > 0 || !!chat.waitsInApp;
    return {
      label: read ? tr("Markeer als gelezen", "Mark as read") : tr("Markeer als ongelezen", "Mark as unread"),
      icon: read ? "mail-open" : "mail", tone: "blue",
      run: () => (rich ? run(chat, { kind: read ? "markReadInNook" : "markUnread" }) : mark(chat, read)),
    };
  }
  /** To the left: More, pin in Nook, and archive in its app where the app takes it; the outermost last, which a full
   * swipe runs (only Archive: a full swipe never opens the menu by itself). */
  function leftSwipes(chat: InboxChatDigest): Swipe[] {
    if (!rich) return [];
    const more: Swipe = {
      label: tr("Meer", "More"), icon: "ellipsis", tone: "smoke",
      run: () => { const el = document.querySelector(`[data-chat="${CSS.escape(chat.id)}"]`); menu = { chat, anchor: (el ?? document.body).getBoundingClientRect() }; },
    };
    const pin: Swipe = chat.pinned
      ? { label: tr("Losmaken", "Unpin"), icon: "pin-off", tone: "amber", run: () => run(chat, { kind: "pin", value: false }) }
      : { label: tr("Vastzetten", "Pin"), icon: "pin", tone: "amber", run: () => run(chat, { kind: "pin", value: true }) };
    return canArchive(chat)
      ? [more, pin, { label: tr("Archiveer", "Archive"), icon: "archive", tone: "blue", run: () => run(chat, { kind: "archive" }) }]
      : [more, pin];
  }
  const canArchive = (chat: InboxChatDigest) => rich && abilities(chat).has("archive");
  function offsetOf(chat: InboxChatDigest, buttons: number): number {
    if (drag?.id === chat.id && drag.axis === "horizontal") return swipeOffset(drag.dx, { right: true, buttons, open: openRow === chat.id, full: canArchive(chat) });
    return openRow === chat.id ? -buttons * SWIPE_BUTTON : 0;
  }
  function move(e: PointerEvent, chat: InboxChatDigest) {
    if (!drag || drag.id !== chat.id) return;
    const dx = e.clientX - drag.x0;
    const dy = e.clientY - drag.y0;
    if (drag.axis === "pending") {
      drag.axis = swipeAxis(dx, dy);
      if (drag.axis === "pending") return;
      up();
      if (drag.axis === "vertical") return void (drag = null);
      (e.currentTarget as HTMLElement).setPointerCapture?.(e.pointerId);
    }
    drag.dx = dx;
  }
  function release(chat: InboxChatDigest) {
    up();
    const d = drag;
    drag = null;
    if (!d || d.id !== chat.id || d.axis !== "horizontal") return;
    swiped = true;
    const lefts = leftSwipes(chat);
    const buttons = lefts.length;
    const full = canArchive(chat);
    const outcome = swipeRelease(swipeOffset(d.dx, { right: true, buttons, open: openRow === chat.id, full }), { right: true, buttons, full });
    openRow = outcome === "open" ? chat.id : null;
    if (outcome === "right") { haptic(); readSwipe(chat).run(); }
    if (outcome === "left") { haptic(); lefts[lefts.length - 1].run(); }
  }
  function cancel() {
    up();
    drag = null;
  }
  function tap(chat: InboxChatDigest) {
    if (held || swiped) return void (swiped = false);
    if (openRow) return void (openRow = null);
    onopen(chat.id);
  }

  async function mark(chat: InboxChatDigest, read: boolean) {
    const r = await companion.call({ op: "inboxMark", item: chat.id, allow: read });
    took(r.view);
    onrefresh();
  }
  const menuSections = $derived<MenuItem[][]>(menu && rich ? chatMenu(menu.chat, (a) => menu && run(menu.chat, a), (c) => (confirming = c), undefined) : menu ? [[
    menu.chat.unread > 0 || menu.chat.waitsInApp
      ? { label: tr("Markeer als gelezen", "Mark as read"), icon: "mail-open", onselect: () => menu && mark(menu.chat, true) }
      : { label: tr("Markeer als ongelezen", "Mark as unread"), icon: "mail", onselect: () => menu && mark(menu.chat, false) },
  ]] : []);
</script>

<div class="tab">
  <div class="scroll">
    <div bind:this={header}>
      <PanelHeader title={tr("Chats", "Chats")} {view} onorb={() => header && onorb((header.querySelector(".orb") as HTMLElement).getBoundingClientRect())} {oncomputers} {ongear} />
    </div>
    <div class="top">
      <ConnectionLine {view} />
      {#if !has(view, Feature.inbox)}
        <EmptyState icon="circle-arrow-down" title={tr("Werk Nook op je Mac bij", "Update Nook on your Mac")} text={tr("Werk Nook op je Mac bij om je chats op je telefoon te lezen en te beantwoorden.", "Update Nook on your Mac to read and answer your chats from your phone.")} />
      {:else}
        {#if message === "chatsaccess"}<Banner icon="lock">{tr("Nook kan de meldingen op je Mac niet lezen: geef het Volledige schijftoegang in Systeeminstellingen.", "Nook cannot read the notifications on your Mac: give it Full Disk Access in System Settings.")}</Banner>{/if}
        {#if !inbox.length && view.phase === "connected"}
          {#if message === "chatsoff"}
            <EmptyState icon="messages-square" title={tr("Chats staan uit op je Mac", "Chats are off on your Mac")} text={tr("Koppel WhatsApp of zet Chats aan in Nook › Instellingen › Koppelingen om hier al je chats te zien.", "Link WhatsApp or turn on Chats in Nook › Settings › Connections to see every chat here.")} />
          {:else}
            <EmptyState icon="messages-square" title={tr("Nog geen chats", "No chats yet")} text={tr("Nieuwe berichten uit WhatsApp en je andere chatapps op je Mac verschijnen hier.", "New messages from WhatsApp and your other chat apps on your Mac show up here.")} />
          {/if}
        {/if}
        {#if rich && (inbox.length || query)}
          <SearchField bind:value={query} placeholder={tr("Zoek chats en berichten", "Search chats and messages")} />
          {#if found === null}
            <div class="chips">
              {#each [[null, tr("Alles", "All")], ["unread", tr("Nieuw", "New")], ["readInNook", tr("Alleen in Nook", "Only in Nook")], ["read", tr("Gelezen", "Read")]] as [value, label] (label)}
                <button class="chip" class:on={read === value} onclick={() => (read = value as ReadState | null)}>{label}{#if value === "unread" && counts.unread}<span class="n">{counts.unread}</span>{:else if value === "readInNook" && counts.readInNook}<span class="n">{counts.readInNook}</span>{/if}</button>
              {/each}
            </div>
            {#if apps.length > 1}
              <div class="chips scrollx">
                <button class="chip" class:on={!app} onclick={() => (app = null)}>{tr("Elke app", "Every app")}</button>
                {#each apps as a (a.app)}<button class="chip" class:on={app === a.app} onclick={() => (app = a.app)}>{a.name}</button>{/each}
              </div>
            {/if}
            {#if kinds.length}
              <div class="segments">{#each kinds as k (k)}<button class="segment" class:on={kind === k} onclick={() => (kind = k)}>{kindTitle(k)}</button>{/each}</div>
            {/if}
          {/if}
        {:else if !rich && inbox.length > 8}
          <SearchField bind:value={query} placeholder={tr("Zoek chats", "Search chats")} />
          <div class="chips">
            <button class="chip" class:on={!unreadOnly} onclick={() => (unreadOnly = false)}>{tr("Alles", "All")}</button>
            <button class="chip" class:on={unreadOnly} onclick={() => (unreadOnly = true)}>{tr("Ongelezen", "Unread")}{#if unreadCount}<span class="n">{unreadCount}</span>{/if}</button>
          </div>
        {/if}
        {#if rich && found !== null}
          {#if searching && !found.length}<p class="none">{tr("Zoeken…", "Searching…")}</p>
          {:else if !found.length}<p class="none">{tr("Geen chat gevonden.", "No chat matches.")}</p>{/if}
        {:else if rich && inbox.length && !chats.length}<p class="none">{emptyRead}</p>
        {:else if !rich && inbox.length && !chats.length}<p class="none">{unreadOnly ? tr("Niets ongelezen.", "Nothing unread.") : tr("Geen chat gevonden.", "No chat matches.")}</p>{/if}
      {/if}
    </div>
    {#if rich && found !== null}
      <div class="rows">{#each found as c, i (c.id)}{@render row(c, i)}{/each}</div>
    {:else if rich}
      {#each groups as g (g.group)}
        <h3 class="group">{#if g.group === "pinned"}<Ico name="pin" size={11} />{/if}{groupTitle(g.group)}</h3>
        <div class="rows">{#each g.chats as c, i (c.id)}{@render row(c, i)}{/each}</div>
      {/each}
    {:else}
      <div class="rows">{#each chats as c, i (c.id)}{@render row(c, i)}{/each}</div>
    {/if}
  </div>
</div>

{#snippet row(c: InboxChatDigest, i: number)}
        {#if i > 0}<div class="rule"></div>{/if}
        {@const typing = typingText(c.typing)}
        {@const lefts = leftSwipes(c)}
        {@const offset = offsetOf(c, lefts.length)}
        {@const right = readSwipe(c)}
        <div class="swipe">
          {#if offset > 0}
            <div class="under start tone-{right.tone}" class:armed={offset >= 80}><Ico name={right.icon} size={20} /><span>{right.label}</span></div>
          {:else if offset < 0}
            <div class="under end" style:width="{lefts.length * SWIPE_BUTTON}px">
              {#each lefts as a (a.label)}
                <button class="action tone-{a.tone}" tabindex={openRow === c.id ? 0 : -1} onclick={() => { openRow = null; haptic(); a.run(); }}><Ico name={a.icon} size={18} /><span>{a.label}</span></button>
              {/each}
            </div>
          {/if}
          <div class="slide" class:dragging={drag?.id === c.id && drag.axis === "horizontal"} style:transform={offset ? `translateX(${offset}px)` : undefined}>
          <button class="row row-press" data-chat={c.id} onclick={() => tap(c)} onpointerdown={(e) => down(e, c)} onpointermove={(e) => move(e, c)} onpointerup={() => release(c)} onpointerleave={() => drag?.axis !== "horizontal" && up()} onpointercancel={cancel} oncontextmenu={(e) => e.preventDefault()}>
            <InboxAvatar id={c.id} name={c.name} app={c.app} size={40} />
            <span class="text">
              <span class="l1"><strong class:unread={c.unread > 0}>{c.name}</strong>{@render marks(c)}<span class="when" class:unread={c.unread > 0}>{chatTime(c.last)}</span></span>
              <span class="l2">
                {#if typing}<span class="prev" style:color="var(--mint)">{typing}</span>
                {:else}<span class="prev two" class:unread={c.unread > 0}>{#if c.ticks}<TicksMark ticks={c.ticks} /> {/if}{c.preview || c.appName}</span>{/if}
                {#if c.unread}<span class="count">{c.unread}</span>{/if}
              </span>
            </span>
          </button>
          </div>
        </div>
{/snippet}

{#snippet marks(c: InboxChatDigest)}
  {#if rich}
    {#if c.account}<span class="mark account">{c.account}</span>{/if}
    {#if c.mutedInApp}<span class="mark" title={tr("Gedempt", "Muted")}><Ico name="bell-off" size={12} /></span>{/if}
    {#if c.pinnedInApp && !c.pinned}<span class="mark"><Ico name="pin" size={12} /></span>{/if}
    {#if readState(c) === "readInNook"}<span class="mark" title={tr("Gelezen in Nook", "Read in Nook")}><Ico name="eye" size={12} /></span>{/if}
  {/if}
{/snippet}
{#if menu}<Menu sections={menuSections} anchor={menu.anchor} title={rich ? menu.chat.name : undefined} onclose={() => (menu = null)} />{/if}
{#if confirming}{@const c = confirming}
  <Dialog title={c.title} message={c.message} onclose={() => (confirming = null)}
    buttons={[{ label: c.button, destructive: true, onselect: c.run }, { label: tr("Annuleer", "Cancel"), bold: true, onselect: () => {} }]} />
{/if}

<style>
  .tab { flex: 1; min-height: 0; display: flex; flex-direction: column; }
  .scroll { flex: 1; overflow-y: auto; padding-bottom: 24px; }
  .top { display: flex; flex-direction: column; gap: 12px; padding: 0 16px 8px; }
  .chips { display: flex; gap: 4px; flex-wrap: wrap; }
  .chips.scrollx { flex-wrap: nowrap; overflow-x: auto; scrollbar-width: none; }
  .chips.scrollx::-webkit-scrollbar { display: none; }
  .chips.scrollx .chip { flex: none; }
  .segments { display: flex; padding: 2px; border-radius: 9px; background: var(--smoke); }
  .segment { flex: 1; padding: 6px 8px !important; border-radius: 7px; font: var(--pt-label) !important; color: var(--text2) !important; }
  .segment.on { background: var(--surface) !important; color: var(--text-strong) !important; }
  .group { display: flex; align-items: center; gap: 4px; margin: 12px 0 2px; padding: 0 20px; font: var(--pt-label); color: var(--text3); }
  .mark { display: inline-flex; align-items: center; color: var(--text3); flex: none; }
  .mark.account { font: var(--pt-caption); max-width: 90px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .chip { display: inline-flex; align-items: center; gap: 4px; padding: 7px 10px !important; border-radius: 8px; background: var(--smoke) !important; color: var(--text-strong) !important; font: var(--pt-label) !important; }
  .chip.on { background: var(--iris) !important; color: var(--on-iris) !important; }
  .n { font: 500 12.57px ui-rounded, var(--font); opacity: 0.7; }
  .none { margin: 0; padding: 24px 0; text-align: center; font: var(--pt-body); color: var(--text2); }
  .rows { padding: 0 8px; }
  .rule { height: 1px; background: var(--separator); margin: 2px 12px; }
  .row { width: 100%; display: flex; align-items: center; gap: 12px; padding: 12px; text-align: left; -webkit-touch-callout: none; user-select: none; touch-action: pan-y; }
  .swipe { position: relative; overflow: hidden; }
  .slide { position: relative; background: var(--canvas); transition: transform 220ms cubic-bezier(0.2, 0.9, 0.25, 1); }
  .slide.dragging { transition: none; }
  .under { position: absolute; top: 0; bottom: 0; display: flex; align-items: center; font: var(--pt-label); }
  .under.start { left: 0; right: 0; gap: 8px; padding-left: 20px; opacity: 0.7; transition: opacity 150ms; }
  .under.start.armed { opacity: 1; }
  .under.end { right: 0; }
  .action { flex: 1; height: 100%; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 4px; font: var(--pt-caption) !important; }
  .tone-blue { background: var(--blue) !important; color: var(--ink) !important; }
  .tone-amber { background: var(--amber) !important; color: var(--ink) !important; }
  .tone-smoke { background: var(--smoke) !important; color: var(--paper) !important; }
  .text { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px; }
  .l1 { display: flex; align-items: baseline; gap: 8px; }
  .l1 strong { flex: 1; min-width: 0; font: var(--pt-strong); color: var(--text-strong); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .l1 strong.unread { color: var(--paper); }
  .when { font: var(--pt-caption); font-variant-numeric: tabular-nums; color: var(--text3); flex: none; }
  .when.unread { color: var(--amber); }
  .l2 { display: flex; align-items: center; gap: 6px; }
  .prev { flex: 1; min-width: 0; font: var(--pt-detail); color: var(--text2); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .prev.two { white-space: normal; display: -webkit-box; -webkit-line-clamp: 2; line-clamp: 2; -webkit-box-orient: vertical; }
  .prev.unread { color: var(--text-strong); }
  .count { min-width: 16px; height: 16px; padding: 0 4px; border-radius: 6px; background: rgba(240, 182, 90, 0.14); color: var(--amber); font: 600 11.4px ui-rounded, var(--font); display: inline-flex; align-items: center; justify-content: center; flex: none; }
</style>
