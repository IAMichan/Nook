<script lang="ts">
  // The Agents tab of the iPhone app (`SessionListView`): the header with Pull requests and New session, then the
  // shelves Working, Waiting on you (a card per session that needs you), Done (finished and not settled yet, each row
  // with its own Settle check and Settle all over the shelf) and, from an older Mac, Recent (the first eight, then Show
  // more), a search once there are more than eight. A row swipes as the Mac's row buttons (settle, pin,
  // snooze to the left, read or unread to the right); touch and hold it for everything else.
  import {
    companion, has, matchesSession, may, needsYouState, sortSessions, Feature,
    type ClientView, type SessionDigest,
  } from "../../lib/companion";
  import { tr } from "../../lib/i18n.svelte";
  import { haptic } from "../../lib/haptics";
  import PanelHeader from "./ui/PanelHeader.svelte";
  import ConnectionLine from "./ui/ConnectionLine.svelte";
  import IconButton from "./ui/IconButton.svelte";
  import SearchField from "../../components/ui/SearchField.svelte";
  import SessionNotice from "./ui/SessionNotice.svelte";
  import ShelfHeader from "./ui/ShelfHeader.svelte";
  import AgentRow, { type RowSwipe } from "./ui/AgentRow.svelte";
  import EmptyState from "../../components/ui/EmptyState.svelte";
  import Menu, { type MenuItem } from "../../components/ui/Menu.svelte";
  import Sheet from "../../components/ui/Sheet.svelte";
  import SnoozePicker from "./SnoozePicker.svelte";
  import WaitingRow from "./ui/WaitingRow.svelte";
  import SessionPrompt from "./SessionPrompt.svelte";
  import { fullSwipes, macListLanes, placeOnPhone, projectGroups, ROW_MENU, sessionSwipeRight, sessionSwipesLeft } from "../../lib/companion-sessions";
  import { sessionMenu } from "./session-menu";

  let { view, act, took, onorb, oncomputers, ongear, onopen, onnew, onpulls, onelsewhere }: {
    view: ClientView;
    act: (f: () => Promise<ClientView>) => Promise<void>;
    took: (v: ClientView) => void;
    onorb: (r: DOMRect) => void;
    /** The quick switcher under the title, with several computers paired. */
    oncomputers?: (r: DOMRect) => void;
    ongear: () => void;
    onopen: (id: string, digest?: SessionDigest) => void;
    onnew: () => void;
    /** Pull requests, pushed on this tab with Back to the list (as the iPhone now opens them). */
    onpulls: () => void;
    /** A session on another paired computer: that computer becomes active and the session opens. */
    onelsewhere?: (mac: string, id: string, digest: SessionDigest) => void;
  } = $props();
  const queuedStarts = $derived((view.outbox ?? []).filter((q) => q.op === "start"));

  // Older sessions than the live list holds, a page at a time, and the Mac's search through all of them (`history`).
  const canHistory = $derived(has(view, Feature.history) && may(view, "read"));
  let older = $state<SessionDigest[]>([]);
  let olderCursor = $state<string | null | undefined>(undefined);
  let olderLoading = $state(false);
  let matches = $state<SessionDigest[]>([]);
  let matchCursor = $state<string | null | undefined>(undefined);
  let matchLoading = $state(false);
  const live = $derived(new Set(view.sessions.map((s) => s.id)));

  async function page(text: string, cursor: string | null | undefined) {
    const r = await companion.call({ op: "history", text: text || undefined, item: cursor ?? undefined });
    if (!r.response) took(r.view);
    return { sessions: (r.response?.sessions ?? []).filter((s) => !live.has(s.id)), cursor: r.response?.cursor ?? null };
  }
  async function moreOlder() {
    olderLoading = true;
    const p = await page("", olderCursor);
    older = [...older, ...p.sessions.filter((s) => !older.some((o) => o.id === s.id))];
    olderCursor = p.cursor;
    olderLoading = false;
  }
  async function moreMatches(text: string, fresh: boolean) {
    matchLoading = true;
    const p = await page(text, fresh ? undefined : matchCursor);
    if (text !== query.trim()) return;
    matches = fresh ? p.sessions : [...matches, ...p.sessions];
    matchCursor = p.cursor;
    matchLoading = false;
  }
  $effect(() => {
    const text = query.trim();
    if (!canHistory || !text) { matches = []; matchCursor = undefined; return; }
    const timer = setTimeout(() => moreMatches(text, true), 350);
    return () => clearTimeout(timer);
  });

  const SHOWN = 8;
  let query = $state("");
  let more = $state(false);
  let header = $state<HTMLDivElement | null>(null);
  let menu = $state<{ session: SessionDigest; anchor: DOMRect } | null>(null);
  let blocked = $state<string | null>(null);
  let picking = $state<SessionDigest | null>(null);
  let open = $state<Record<string, boolean>>(readShelves());

  function readShelves(): Record<string, boolean> {
    try { return JSON.parse(localStorage.getItem("companion.shelves") ?? "{}"); } catch { return {}; }
  }
  function toggle(shelf: string) {
    haptic();
    open[shelf] = !(open[shelf] ?? true);
    try { localStorage.setItem("companion.shelves", JSON.stringify(open)); } catch { /* remembered for this visit */ }
  }

  // The phone's shelves (`SessionShelf.onPhone`): what is at work, what waits on you, then the Mac's Pinned, the rest,
  // Snoozed and Settled. A computer without `agentsTab` pins, snoozes and settles nothing, so its sessions stay where
  // they were.
  let prompt = $state<{ kind: "rename" | "delete" | "end"; session: SessionDigest } | null>(null);
  const all = $derived(sortSessions(view.sessions).filter((s) => !query.trim() || matchesSession(s, query)));
  const shelves = $derived(placeOnPhone(all));
  // The Mac's own list when the Mac says where each session goes (`SessionListPlace`): the same sections and order as
  // its sidebar, Active under its projects when it groups by project.
  const mac = $derived(macListLanes(all));
  const waiting = $derived(sortSessions(shelves.needsYou));
  const working = $derived(shelves.working);
  const done = $derived(shelves.done);
  const recent = $derived(shelves.active);
  const shownRecent = $derived(more || query.trim() ? recent : recent.slice(0, SHOWN));

  function newSession() {
    if (!has(view, Feature.start)) return void (blocked = tr("Deze Mac kan nog geen sessies starten vanaf de telefoon. Werk Nook bij op je Mac.", "This Mac cannot start sessions from the phone yet. Update Nook on your Mac."));
    if (!may(view, "operate")) return void (blocked = tr("Sessies starten staat uit voor deze iPhone in Nook op je Mac.", "Starting sessions is turned off for this phone in Nook on your Mac."));
    haptic();
    onnew();
  }

  async function manage(session: SessionDigest, action: string, text?: string) {
    haptic();
    const r = await companion.call({ op: "manage", session: session.id, item: action, text });
    took(r.view);
    return r.response;
  }

  // A row's swipes (`sessionSwipesLeft`, `sessionSwipeRight`), as the iPhone's `SessionSwipes`.
  const offeredOf = (s: SessionDigest) => (has(view, Feature.manage) && may(view, "operate") ? (s.actions ?? []) : []);
  /** The Mac lists Settle for the session and this phone may manage sessions. */
  const canSettle = (s: SessionDigest) => offeredOf(s).includes("settle");
  const settles = $derived(done.filter(canSettle));
  function swipe(s: SessionDigest, action: string): RowSwipe {
    const run = () => void manage(s, action);
    switch (action) {
      case "settle": return { label: tr("Afronden", "Settle"), icon: "check", tone: "mint", run };
      case "reopen": return { label: tr("Heropenen", "Reopen"), icon: "undo-2", tone: "smoke", run };
      case "pin": return { label: tr("Vastzetten", "Pin"), icon: "pin", tone: "amber", run };
      case "unpin": return { label: tr("Losmaken", "Unpin"), icon: "pin-off", tone: "amber", run };
      case "snoozeHour": return { label: tr("Snooze", "Snooze"), icon: "clock", tone: "smoke", run };
      case "unsnooze": return { label: tr("Snooze opheffen", "Cancel snooze"), icon: "alarm-clock", tone: "smoke", run };
      case "archive": return { label: tr("Archiveer", "Archive"), icon: "archive", tone: "smoke", run };
      case "end": return { label: tr("Beëindig sessie", "End session"), icon: "circle-x", tone: "coral", run };
      case "markRead": return { label: tr("Markeer als gelezen", "Mark as read"), icon: "mail-open", tone: "blue", run };
      default: return { label: tr("Markeer als ongelezen", "Mark as unread"), icon: "mail", tone: "blue", run };
    }
  }
  const leftOf = (s: SessionDigest) => sessionSwipesLeft(offeredOf(s)).map((a) => swipe(s, a));
  const rightOf = (s: SessionDigest) => { const a = sessionSwipeRight(offeredOf(s)); return a ? swipe(s, a) : null; };
  const fullOf = (s: SessionDigest) => fullSwipes(sessionSwipesLeft(offeredOf(s))[0]);
  async function settleEvery(list: SessionDigest[]) {
    haptic();
    for (const s of list) await manage(s, "settle");
  }

  // The Mac's row menu, in its order (`ROW_MENU`).
  const menuSections = $derived.by<MenuItem[][]>(() => {
    if (!menu) return [];
    const s = menu.session;
    const offered = has(view, Feature.manage) && may(view, "operate") ? (s.actions ?? []) : [];
    return sessionMenu(ROW_MENU, s, offered, {
      run: (action) => void manage(s, action),
      ask: (kind) => (prompt = { kind, session: s }),
      pickTime: () => (picking = s),
      fork: async () => { const created = (await manage(s, "fork"))?.created; if (created) onopen(created); },
    });
  });
</script>

{#snippet row(s: SessionDigest, settles = false)}
  <div style:padding-left="{(s.place?.depth ?? 0) * 16}px"><AgentRow session={s} onopen={() => onopen(s.id)} onhold={(r) => (menu = { session: s, anchor: r })} left={leftOf(s)} right={rightOf(s)} full={fullOf(s)} onsettle={settles && canSettle(s) ? () => void manage(s, "settle") : undefined} settleLabel={tr("Afronden", "Settle")} /></div>
{/snippet}

<div class="tab">
  <div class="scroll">
    <div bind:this={header}>
      <PanelHeader title={tr("Agents", "Agents")} {view} onorb={() => header && onorb((header.querySelector(".orb") as HTMLElement).getBoundingClientRect())} {oncomputers} {ongear}>
        {#snippet buttons()}
          {#if has(view, Feature.pullRequests) && may(view, "read")}<IconButton icon="nook-pr-open" label={tr("Pull requests", "Pull requests")} onclick={() => { haptic(); onpulls(); }} />{/if}
          <IconButton icon="square-pen" label={tr("Nieuwe sessie", "New session")} onclick={newSession} />
        {/snippet}
      </PanelHeader>
    </div>
    <div class="top">
      <ConnectionLine {view} />
      {#if view.sessions.length > SHOWN || canHistory || has(view, Feature.agentsTab)}
        <div class="searchrow">
          <div class="grow"><SearchField bind:value={query} placeholder={tr("Zoek sessies", "Search sessions")} /></div>
        </div>
      {/if}
      {#if query.trim() && !all.length && !matches.length && !matchLoading}<p class="none">{tr("Geen sessie gevonden.", "No session matches.")}</p>{/if}
      {#each queuedStarts as q (q.id)}
        <WaitingRow icon="square-pen" title={q.text} detail={tr("Nieuwe sessie · wacht op je Mac", "New session · waiting for your Mac")} ondiscard={async () => took(await companion.discard(q.id))} />
      {/each}
    </div>
    {#if mac}
      {#if !mac.working.length && !mac.waiting.length && (mac.active.length || mac.pinned.length) && !query.trim()}
        <p class="calm"><span class="tick" aria-hidden="true">✓</span>{tr("Alles rustig. Er hoeft nu niets van je.", "All calm. Nothing needs you right now.")}</p>
      {/if}
      {#if mac.working.length}
        <ShelfHeader title={tr("Aan het werk", "Working")} count={mac.working.length} open={open.working ?? true} ontoggle={() => toggle("working")} />
        {#if open.working ?? true}{#each mac.working as s (s.id)}{@render row(s)}{/each}{/if}
      {/if}
      {#if mac.waiting.length}
        <h3 class="older on">{tr("Wacht op jou", "Waiting on you")}<span class="badge">{mac.waiting.length}</span></h3>
        <div class="top">
          {#each mac.waiting as s (s.id)}<SessionNotice {view} session={s} onopen={() => onopen(s.id)} {act} />{/each}
        </div>
      {/if}
      {#if mac.pinned.length}
        <ShelfHeader title={tr("Vastgezet", "Pinned")} count={mac.pinned.length} open={open.pinned ?? true} ontoggle={() => toggle("pinned")} />
        {#if open.pinned ?? true}{#each mac.pinned as s (s.id)}{@render row(s)}{/each}{/if}
      {/if}
      {#if mac.active.length}
        {@const macSettles = mac.active.filter(canSettle)}
        <div class="shelf">
          <div class="grow"><ShelfHeader title={tr("Klaar", "Done")} count={mac.active.length} open={open.done ?? true} ontoggle={() => toggle("done")} /></div>
          {#if (open.done ?? true) && macSettles.length > 1}
            <button class="all press" onclick={() => settleEvery(macSettles)}>{tr("Alles afronden", "Settle all")}</button>
          {/if}
        </div>
        {#if open.done ?? true}
          {#if mac.grouped}
            {#each projectGroups(mac.active) as g (g.folder)}
              <ShelfHeader title={g.folder || tr("Geen map", "No folder")} count={g.sessions.length} open={open["p:" + g.folder] ?? true} ontoggle={() => toggle("p:" + g.folder)} />
              {#if open["p:" + g.folder] ?? true}{#each g.sessions as s (s.id)}{@render row(s, true)}{/each}{/if}
            {/each}
          {:else}
            {#each mac.active as s (s.id)}{@render row(s, true)}{/each}
          {/if}
        {/if}
      {/if}
      {#each [["snoozed", tr("Gesnoozed", "Snoozed"), mac.snoozed], ["settled", tr("Afgerond", "Settled"), mac.settled]] as [key, title, list] (key)}
        {@const items = list as SessionDigest[]}
        {#if items.length}
          <ShelfHeader title={title as string} count={items.length} open={open[key as string] ?? key !== "settled"} ontoggle={() => { haptic(); open[key as string] = !(open[key as string] ?? key !== "settled"); try { localStorage.setItem("companion.shelves", JSON.stringify(open)); } catch { /* remembered for this visit */ } }} />
          {#if open[key as string] ?? key !== "settled"}{#each items as s (s.id)}{@render row(s)}{/each}{/if}
        {/if}
      {/each}
    {:else}
    {#if !working.length && !waiting.length && !done.length && all.length && !query.trim()}
      <p class="calm"><span class="tick" aria-hidden="true">✓</span>{tr("Alles rustig. Er hoeft nu niets van je.", "All calm. Nothing needs you right now.")}</p>
    {/if}
    {#if working.length}
      <ShelfHeader title={tr("Aan het werk", "Working")} count={working.length} open={open.working ?? true} ontoggle={() => toggle("working")} />
      {#if open.working ?? true}
        {#each working as s (s.id)}{@render row(s)}{/each}
      {/if}
    {/if}
    {#if waiting.length}
      <h3 class="older on">{tr("Wacht op jou", "Waiting on you")}<span class="badge">{waiting.length}</span></h3>
      <div class="top">
        {#each waiting as s (s.id)}
          <SessionNotice {view} session={s} onopen={() => onopen(s.id)} {act} />
        {/each}
      </div>
    {/if}
    {#if done.length}
      <div class="shelf">
        <div class="grow"><ShelfHeader title={tr("Klaar", "Done")} count={done.length} open={open.done ?? true} ontoggle={() => toggle("done")} /></div>
        {#if (open.done ?? true) && settles.length > 1}
          <button class="all press" onclick={() => settleEvery(settles)}>{tr("Alles afronden", "Settle all")}</button>
        {/if}
      </div>
      {#if open.done ?? true}
        {#each done as s (s.id)}{@render row(s, true)}{/each}
      {/if}
    {/if}
    {#if shelves.pinned.length}
      <ShelfHeader title={tr("Vastgezet", "Pinned")} count={shelves.pinned.length} open={open.pinned ?? true} ontoggle={() => toggle("pinned")} />
      {#if open.pinned ?? true}
        {#each shelves.pinned as s (s.id)}{@render row(s)}{/each}
      {/if}
    {/if}

    {#if recent.length}
      <ShelfHeader title={tr("Recent", "Recent")} count={recent.length} open={open.recent ?? true} ontoggle={() => toggle("recent")} />
      {#if open.recent ?? true}
        {#each shownRecent as s (s.id)}{@render row(s)}{/each}
        {#if shownRecent.length < recent.length}
          <button class="more press" onclick={() => (more = true)}>{tr("Toon er nog {n}", "Show {n} more", { n: recent.length - shownRecent.length })}</button>
        {/if}
      {/if}
    {/if}

    {#if shelves.snoozed.length}
      <ShelfHeader title={tr("Gesnoozed", "Snoozed")} count={shelves.snoozed.length} open={open.snoozed ?? true} ontoggle={() => toggle("snoozed")} />
      {#if open.snoozed ?? true}
        {#each shelves.snoozed as s (s.id)}{@render row(s)}{/each}
      {/if}
    {/if}
    {#if shelves.settled.length}
      <ShelfHeader title={tr("Afgerond", "Settled")} count={shelves.settled.length} open={open.settled ?? false} ontoggle={() => { haptic(); open.settled = !(open.settled ?? false); try { localStorage.setItem("companion.shelves", JSON.stringify(open)); } catch { /* remembered for this visit */ } }} />
      {#if open.settled ?? false}
        {#each shelves.settled as s (s.id)}{@render row(s)}{/each}
      {/if}
    {/if}

    {/if}

    {#if canHistory && !query.trim() && (mac || ((open.recent ?? true) && shownRecent.length === recent.length))}
      {#if older.length}
        <ShelfHeader title={tr("Ouder", "Older")} count={older.length} open={open.older ?? true} ontoggle={() => toggle("older")} />
        {#if open.older ?? true}{#each older as s (s.id)}<AgentRow session={s} onopen={() => onopen(s.id, s)} />{/each}{/if}
      {/if}
      {#if olderCursor !== null}
        <button class="more press" disabled={olderLoading} onclick={moreOlder}>{#if olderLoading}<span class="mini"></span>{:else}{older.length ? tr("Meer oudere sessies tonen", "Show more older sessions") : tr("Oudere sessies tonen", "Show older sessions")}{/if}</button>
      {/if}
    {/if}
    {#if canHistory && query.trim() && (matches.length || matchLoading)}
      <h3 class="older">{tr("Oudere treffers", "Older matches")}</h3>
      {#each matches as s (s.id)}<AgentRow session={s} onopen={() => onopen(s.id, s)} />{/each}
      {#if matchCursor || matchLoading}
        <button class="more press" disabled={matchLoading} onclick={() => moreMatches(query.trim(), false)}>{#if matchLoading}<span class="mini"></span>{:else}{tr("Meer treffers", "More matches")}{/if}</button>
      {/if}
    {/if}

    {#each view.others ?? [] as other (other.id)}
      {@const needy = other.sessions.filter((x) => x.items.length > 0 || needsYouState(x.attention)).length}
      <h3 class="older on">{tr("Op {mac}", "On {mac}", { mac: other.name })}{#if needy}<span class="badge">{needy}</span>{/if}{#if !other.reachable}<span class="away">· {tr("niet bereikbaar", "not reachable")}</span>{/if}</h3>
      {#each sortSessions(other.sessions).slice(0, 10) as s (s.id)}<AgentRow session={s} onopen={() => onelsewhere?.(other.id, s.id, s)} />{/each}
    {/each}

    {#if !view.sessions.length && view.phase === "connected"}
      <EmptyState icon="layers" title={tr("Geen sessies", "No sessions")} text={tr("Sessies van je coding-agents op je Mac verschijnen hier.", "Sessions of your coding agents on your Mac show up here.")} action={tr("Nieuwe sessie", "New session")} onaction={newSession} />
    {/if}
  </div>
</div>

{#if picking}
  {@const target = picking}
  <Sheet onclose={() => (picking = null)}><SnoozePicker title={target.title} onclose={() => (picking = null)} onpick={async (at) => { const r = await companion.call({ op: "manage", session: target.id, item: "snoozeUntil", text: String(at) }); took(r.view); }} /></Sheet>
{/if}
{#if menu}<Menu sections={menuSections} anchor={menu.anchor} onclose={() => (menu = null)} />{/if}
{#if prompt}
  {@const p = prompt}
  <SessionPrompt kind={p.kind} session={p.session} onclose={() => (prompt = null)} onrun={(action, text) => void manage(p.session, action, text)} />
{/if}
{#if blocked}
  <div class="alert-scrim"><div class="alert"><p>{blocked}</p><button onclick={() => (blocked = null)}>OK</button></div></div>
{/if}

<style>
  .tab { flex: 1; min-height: 0; display: flex; flex-direction: column; }
  .scroll { flex: 1; overflow-y: auto; padding-bottom: 24px; }
  .top { display: flex; flex-direction: column; gap: 12px; padding: 0 16px; }
  .searchrow { display: flex; align-items: center; gap: 6px; }
  .grow { flex: 1; min-width: 0; }
  .shelf { display: flex; align-items: center; }
  .all { flex: none; margin: 8px 16px 0 0; padding: 6px 8px !important; font: var(--pt-label) !important; color: var(--text2) !important; }
  .calm { margin: 0; padding: 12px 20px 0; display: flex; align-items: center; gap: 8px; font: var(--pt-body); color: var(--text2); }
  .tick { display: inline-flex; align-items: center; justify-content: center; width: 16px; height: 16px; border-radius: 50%; background: var(--mint); color: var(--canvas); font: var(--pt-caption); font-weight: 700; }
  .none { margin: 0; padding: 24px 0; text-align: center; font: var(--pt-body); color: var(--text2); }
  .on { display: flex; align-items: center; gap: 6px; }
  .badge { min-width: 16px; height: 16px; padding: 0 4px; border-radius: 6px; background: rgba(240, 182, 90, 0.14); color: var(--amber); font: 600 11.4px ui-rounded, var(--font); display: inline-flex; align-items: center; justify-content: center; }
  .away { font: var(--pt-caption); color: var(--text3); }
  .older { margin: 0; padding: 16px 20px 4px; font: var(--pt-label); color: var(--text3); }
  .mini { display: inline-block; width: 12px; height: 12px; border-radius: 50%; border: 2px solid var(--text3); border-top-color: transparent; animation: spin 0.8s linear infinite; }
  @keyframes spin { to { transform: rotate(360deg); } }
  .more { width: calc(100% - 16px); margin: 0 8px; min-height: 40px; font: var(--pt-label) !important; color: var(--text2) !important; }
  .alert-scrim { position: fixed; inset: 0; z-index: 60; background: rgba(0, 0, 0, 0.45); display: flex; align-items: center; justify-content: center; }
  .alert { width: 270px; background: rgba(37, 37, 37, 0.96); border-radius: 14px; overflow: hidden; text-align: center; }
  .alert p { margin: 0; padding: 20px 16px; font: var(--pt-control); }
  .alert button { width: 100%; height: 44px; border-top: 0.5px solid rgba(255, 255, 255, 0.12) !important; color: var(--blue) !important; font: 600 17px var(--font) !important; }
</style>
