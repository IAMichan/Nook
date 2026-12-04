<script lang="ts">
  // Who a chat is with (`ChatsInfoSheet` + `ChatInfoPanel`), from its face or name in the header: the picture, the
  // name, the app and account, action tiles (call, video, media, app), "Media, links and docs" summary + full page,
  // what the app says about the chat (description, facts, created by/on, rules, members), common groups, export, and
  // chat actions. Works for every chat app.
  import { openUrl } from "@tauri-apps/plugin-opener";
  import { appName, type Bubble, type ChatEntry } from "../../lib/chats-list";
  import { chatsApi, connectorsApi, type ChatProfile, type CommonGroup, type InboxMessage } from "../../lib/connectors";
  import { duration, ME, noticeText } from "../../lib/chat-notice";
  import { buildSharedItems, mergeProfile, whatsappPhoneFromId, type SharedSection } from "../../lib/chat-shared";
  import { save as saveDialog } from "@tauri-apps/plugin-dialog";
  import { canCallChat, type CallKind } from "../../lib/chats-call";
  import { activeCall } from "../../lib/chats-call.svelte";
  import { whatsapp } from "../../lib/whatsapp.svelte";
  import { locale as appLocale, tr } from "../../lib/i18n.svelte";
  import Ico from "../../components/ui/Ico.svelte";
  import CallIcon from "./CallIcon.svelte";
  import ChatFace from "./ChatFace.svelte";
  import ChatSharedPage from "./ChatSharedPage.svelte";
  import { chatMenu } from "./chat-actions.svelte";
  import { invoke } from "@tauri-apps/api/core";

  let { entry, people, profile, bubbles = [], onopenchat, anchor, onclose, onclosechat }: {
    entry: ChatEntry;
    people: string[];
    /** What the chat's app says about the chat itself. */
    profile?: ChatProfile;
    /** The chat's messages, for shared media/links/docs and exporting. */
    bubbles?: Bubble[];
    onopenchat?: (key: string) => void;
    anchor: DOMRect;
    onclose: () => void;
    onclosechat: () => void;
  } = $props();

  const app = $derived(appName(entry.app));
  const loc = $derived(appLocale());
  const dateFmt = $derived(new Intl.DateTimeFormat(loc, { dateStyle: "medium" }));
  const isWhatsApp = $derived(entry.app === "whatsapp");

  // Live profile enriched from the backend (including WhatsApp's gateway `/group/info`, `/user/info`, business profile).
  let fetchedProfile = $state<ChatProfile | null>(null);
  let extraBubbles = $state<Bubble[] | null>(null);
  let hasOlder = $state(false);
  let sharedOpen = $state(false);
  let sharedSection = $state<SharedSection>("media");

  $effect(() => {
    const key = entry.key;
    fetchedProfile = null;
    extraBubbles = null;
    hasOlder = isWhatsApp && bubbles.length > 0;
    let cancelled = false;
    chatsApi.profile(key).then((p) => { if (!cancelled) fetchedProfile = p; }).catch(() => {});
    chatsApi.thread(key).then((t) => {
      if (cancelled || !t) return;
      hasOlder = t.hasOlder || (isWhatsApp && t.messages.length > 0);
      if (t.profile) fetchedProfile = mergeProfile(fetchedProfile, t.profile) ?? t.profile;
    }).catch(() => {});
    return () => { cancelled = true; };
  });

  function inboxToBubbles(messages: InboxMessage[]): Bubble[] {
    return messages.map((m) => ({
      id: m.id,
      sender: m.sender,
      text: m.text,
      media: m.media ?? { kind: "none" },
      date: m.date,
      fromMe: m.fromMe,
      receipt: m.receipt ?? null,
      edited: !!m.edited,
      deleted: !!m.deleted,
      replyTo: m.replyTo ?? null,
      reactions: m.reactions ?? [],
      versions: m.versions ?? [],
      poll: m.poll,
      membership: m.membership,
      groupChange: m.groupChange,
    }));
  }

  const allBubbles = $derived(extraBubbles ?? bubbles);
  const shared = $derived(buildSharedItems(allBubbles));
  const previews = $derived(whatsapp.card?.conversation.id === entry.id ? whatsapp.card.previews : {});

  const fullProfile = $derived.by(() => {
    const merged = mergeProfile(fetchedProfile, profile);
    if (!entry.isGroup && !merged?.phone && isWhatsApp) {
      const derivedPhone = whatsappPhoneFromId(entry.id);
      if (derivedPhone) return { ...(merged ?? {}), phone: derivedPhone };
    }
    return merged;
  });

  const handle = $derived(entry.isGroup ? "" : fullProfile?.phone ?? fullProfile?.username ?? "");
  const subtitle = $derived([handle, entry.account ? `${app} · ${entry.account}` : app].filter(Boolean).join(" · "));

  const groupSize = $derived.by(() => {
    if (!entry.isGroup) return null;
    if (people.length > 0) return people.length + (people.includes(ME) ? 0 : 1);
    return fullProfile?.memberCount && fullProfile.memberCount > 0 ? fullProfile.memberCount : null;
  });

  const admins = $derived(fullProfile?.admins ?? []);
  const adminNames = $derived(new Set(admins.filter((a) => a !== ME)));
  // Admins first, then the rest, each by name (`ChatInfoButton.sorted`).
  const sortedPeople = $derived([...people].sort((a, b) => Number(adminNames.has(b)) - Number(adminNames.has(a)) || a.localeCompare(b)));

  function personLabel(name: string): string {
    return name === ME ? tr("Jij", "You") : name;
  }

  function formatDay(iso?: string): string | null {
    if (!iso) return null;
    const d = new Date(iso);
    return Number.isNaN(d.getTime()) ? null : dateFmt.format(d);
  }

  const aboutAttribution = $derived.by(() => {
    const by = fullProfile?.aboutBy;
    if (!by) return null;
    const since = formatDay(fullProfile?.aboutSince);
    const who = personLabel(by);
    return since
      ? `${tr("Ingesteld door {who}", "Set by {who}", { who })} · ${since}`
      : tr("Ingesteld door {who}", "Set by {who}", { who });
  });

  const createdLine = $derived.by(() => {
    const who = fullProfile?.createdBy ? personLabel(fullProfile.createdBy) : null;
    const date = formatDay(fullProfile?.created);
    if (who && date) return tr("Gemaakt door {who} op {date}", "Created by {who} on {date}", { who, date });
    if (who) return tr("Gemaakt door {who}", "Created by {who}", { who });
    if (date) return tr("Gemaakt op {date}", "Created on {date}", { date });
    return null;
  });

  const facts = $derived(
    [
      [tr("Eigen naam", "Their own name"), fullProfile?.ownName],
      [tr("Gebruikersnaam", "Username"), fullProfile?.username],
      [tr("Telefoon", "Phone"), fullProfile?.phone],
      [tr("E-mail", "Email"), fullProfile?.email],
      [tr("Functie", "Job title"), fullProfile?.title],
      [tr("Bedrijf", "Business"), fullProfile?.business],
      [tr("Categorie", "Category"), fullProfile?.category],
      [tr("Adres", "Address"), fullProfile?.address],
      [tr("Website", "Website"), fullProfile?.website],
      [tr("Locatie", "Location"), fullProfile?.location],
      [tr("Tijdzone", "Time zone"), fullProfile?.timeZone],
      [entry.isGroup ? tr("Uitnodigingslink", "Invite link") : tr("Link", "Link"), fullProfile?.link],
    ].filter((f): f is [string, string] => !!f[1]?.trim()),
  );

  const rules = $derived(
    [
      createdLine ?? "",
      fullProfile?.verified ? tr("Geverifieerd", "Verified") : "",
      fullProfile?.bot ? tr("Bot", "Bot") : "",
      fullProfile?.blocked ? tr("Je hebt dit contact geblokkeerd", "You blocked this contact") : "",
      fullProfile?.adminsOnly ? tr("Alleen beheerders kunnen berichten sturen", "Only admins can send messages") : "",
      fullProfile?.locked ? tr("Alleen beheerders kunnen de groepsinfo wijzigen", "Only admins can edit the group info") : "",
      fullProfile?.disappearAfter ? tr("Berichten verdwijnen na {time}", "Messages disappear after {time}", { time: duration(fullProfile.disappearAfter) }) : "",
    ].filter(Boolean),
  );

  // The groups you share with this person (`ChatCommonGroups`), from every chat of the same app.
  let groups = $state<CommonGroup[]>([]);
  let allGroups = $state(false);
  const GROUPS_SHOWN = 3;
  const PREVIEWS_SHOWN = 4;
  $effect(() => {
    if (entry.isGroup) return;
    chatsApi.commonGroups(entry.key).then((g) => (groups = g)).catch(() => {});
  });

  function openShared(picked: SharedSection) {
    sharedSection = picked;
    sharedOpen = true;
  }

  function openSharedFile(message: Bubble) {
    if (isWhatsApp) {
      connectorsApi.whatsappOpenFile(entry.id, message.id).catch(() => {});
    } else {
      activeCall.openApp(entry.app);
    }
  }

  async function loadOlderShared(): Promise<boolean> {
    let any = false;
    for (let i = 0; i < 4; i++) {
      const more = await chatsApi.older(entry.key).catch(() => false);
      if (!more) {
        hasOlder = false;
        break;
      }
      any = true;
    }
    const t = await chatsApi.thread(entry.key).catch(() => null);
    if (t) {
      extraBubbles = inboxToBubbles(t.messages);
      hasOlder = t.hasOlder;
    }
    return any;
  }

  function isLinkValue(value: string): boolean {
    return /^https?:\/\//i.test(value.trim());
  }

  // Every message as "date Who: text", in a text file (`exportChat`); lines about the group read as themselves.
  async function exportChat() {
    onclose();
    const safe = entry.name.replace(/[\\/:*?"<>|]/g, "-");
    const path = await saveDialog({ defaultPath: `${safe}.txt`, filters: [{ name: "Text", extensions: ["txt"] }] }).catch(() => null);
    if (!path) return;
    const when = (iso: string) => new Date(iso).toLocaleString();
    const lines = allBubbles.map((m) => {
      const notice = noticeText(m);
      if (notice) return `${when(m.date)} ${notice}`;
      const who = m.fromMe ? tr("Jij", "You") : m.sender || entry.name;
      const body = m.deleted ? tr("Dit bericht is verwijderd", "This message was deleted") : m.text || (m.media.kind !== "none" ? (m.media.name ?? m.media.kind) : "");
      return `${when(m.date)} ${who}: ${body}`;
    });
    await chatsApi.exportChat(path.toLowerCase().endsWith(".txt") ? path : `${path}.txt`, `${entry.name} · ${app}\n\n${lines.join("\n")}\n`).catch(() => {});
  }

  const canCall = $derived(canCallChat(entry.app, entry.isGroup));
  const rows = $derived(chatMenu(entry, onclosechat).flat());

  // What you keep about this person (`ChatPersonNotes`): a note and a birthday, which Today shows on the day.
  let note = $state("");
  let birthday = $state("");
  $effect(() => {
    if (entry.isGroup) return;
    invoke<{ note: string; birthday: string | null }>("person_note", { key: entry.key })
      .then((n) => { note = n.note; birthday = n.birthday ? `2024-${n.birthday}` : ""; })
      .catch(() => {});
  });
  function savePerson() {
    invoke("person_note_set", { key: entry.key, note, birthday: birthday ? birthday.slice(5) : null }).catch(() => {});
  }

  function startCall(kind: CallKind) {
    onclose();
    activeCall.start(entry, kind);
  }

  $effect(() => {
    const esc = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.stopPropagation();
      if (sharedOpen) sharedOpen = false;
      else onclose();
    };
    window.addEventListener("keydown", esc, true);
    return () => window.removeEventListener("keydown", esc, true);
  });
</script>

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions -->
<div class="scrim" onclick={onclose}>
  <div
    class="panel"
    class:shared-open={sharedOpen}
    role="dialog"
    aria-label={entry.name}
    tabindex="-1"
    style:top="{anchor.bottom + 6}px"
    style:left="{Math.max(12, anchor.left)}px"
    onclick={(e) => e.stopPropagation()}
  >
    {#if sharedOpen}
      <ChatSharedPage
        {entry}
        items={shared}
        bind:section={sharedSection}
        {previews}
        canLoadOlder={hasOlder}
        onloadolder={loadOlderShared}
        onopenfile={openSharedFile}
        onback={() => (sharedOpen = false)}
      />
    {:else}
      <div class="info-scroll">
        <div class="identity">
          <ChatFace id={entry.id} app={entry.app} name={entry.name} size={76} />
          <strong>{entry.name}</strong>
          <span class="sub">{subtitle}</span>
          {#if groupSize}
            <span class="group-size">{tr("Groep · {n} personen", "Group · {n} people", { n: groupSize })}</span>
          {/if}
        </div>

        <div class="tiles">
          {#if canCall}
            <button type="button" class="tile" title={tr("Bel in {app}", "Call in {app}", { app })} onclick={() => startCall("voice")}>
              <CallIcon name="phone" size={16} />
              <span>{tr("Bel", "Call")}</span>
            </button>
            <button type="button" class="tile" title={tr("Bel in {app}", "Call in {app}", { app })} onclick={() => startCall("video")}>
              <CallIcon name="video" size={16} />
              <span>{tr("Video", "Video")}</span>
            </button>
          {/if}
          <button type="button" class="tile" title={tr("Media, links en docs", "Media, links and docs")} onclick={() => openShared("media")}>
            <Ico name="image" size={16} />
            <span>{tr("Media", "Media")}</span>
          </button>
          <button type="button" class="tile" title={tr("Open {app}", "Open {app}", { app })} onclick={() => { onclose(); activeCall.openApp(entry.app); }}>
            <Ico name="external-link" size={16} />
            <span>{app}</span>
          </button>
        </div>

        <div class="section">
          <span class="label">{tr("Media", "Media")}</span>
          <div class="card">
            <button type="button" class="row shared-row" onclick={() => openShared("media")}>
              <Ico name="image" size={14} />
              <span class="row-grow">{tr("Media, links en docs", "Media, links and docs")}</span>
              <span class="count-val">{shared.count}</span>
              <Ico name="chevron-right" size={12} />
            </button>
            {#if shared.media.length}
              <div class="preview-strip">
                {#each shared.media.slice(0, PREVIEWS_SHOWN) as file (file.id)}
                  {@const img = previews[file.id]?.image ?? null}
                  <button
                    type="button"
                    class="preview-tile"
                    onclick={() => openSharedFile(file.message)}
                    aria-label={file.kind === "video" ? tr("Video", "Video") : file.kind === "gif" ? tr("GIF", "GIF") : tr("Foto", "Photo")}
                  >
                    {#if img}
                      <img src={img} alt="" loading="lazy" />
                    {:else}
                      <Ico name={file.kind === "video" ? "video" : "image"} size={14} />
                    {/if}
                    {#if file.kind === "video" || file.kind === "gif"}
                      <span class="mini-badge">
                        {#if file.kind === "video"}<Ico name="play" size={8} fill="currentColor" />{:else}{tr("GIF", "GIF")}{/if}
                      </span>
                    {/if}
                  </button>
                {/each}
              </div>
            {/if}
            {#if shared.links.length || shared.docs.length}
              <div class="chips">
                {#if shared.links.length}
                  <button type="button" class="chip" onclick={() => openShared("links")}>
                    <Ico name="link" size={11} />
                    <span>{tr("{n} links", "{n} links", { n: shared.links.length })}</span>
                  </button>
                {/if}
                {#if shared.docs.length}
                  <button type="button" class="chip" onclick={() => openShared("docs")}>
                    <Ico name="file-text" size={11} />
                    <span>{tr("{n} docs", "{n} docs", { n: shared.docs.length })}</span>
                  </button>
                {/if}
              </div>
            {/if}
          </div>
        </div>

        {#if fullProfile?.about && entry.isGroup}
          <div class="section">
            <span class="label">{tr("Beschrijving", "Description")}</span>
            <div class="card text">
              <p>{fullProfile.about}</p>
              {#if aboutAttribution}<small class="meta-note">{aboutAttribution}</small>{/if}
            </div>
          </div>
        {/if}

        {#if entry.isGroup && facts.length}
          <div class="card person">
            {#each facts as [label, value] (label)}
              <div class="fact">
                <span>{label}</span>
                {#if isLinkValue(value)}
                  <button type="button" class="fact-link" onclick={() => openUrl(value).catch(() => {})}>{value}</button>
                {:else}
                  <b>{value}</b>
                {/if}
              </div>
            {/each}
          </div>
        {/if}

        {#if rules.length}
          <div class="rules">{#each rules as r (r)}<span>{r}</span>{/each}</div>
        {/if}

        {#if entry.isGroup && people.length}
          <div class="section">
            <span class="label">{tr("{n} leden", "{n} members", { n: groupSize ?? people.length + 1 })}</span>
            <div class="card members">
              <span class="member">{tr("Jij", "You")}{#if admins.includes(ME)}<em>{tr("Beheerder", "Admin")}</em>{/if}</span>
              {#each sortedPeople as p (p)}<span class="member"><ChatFace id={p} app={entry.app} name={p} size={20} badge={false} />{p}{#if adminNames.has(p)}<em>{tr("Beheerder", "Admin")}</em>{/if}</span>{/each}
            </div>
          </div>
        {:else if entry.isGroup && fullProfile?.memberCount}
          <div class="rules"><span>{tr("{n} leden", "{n} members", { n: fullProfile.memberCount })}</span></div>
        {/if}

        {#if !entry.isGroup}
          <div class="section">
            <span class="label">{tr("Over {name}", "About {name}", { name: entry.name })}</span>
            <div class="card person">
              {#if fullProfile?.about}
                <p class="bio">{fullProfile.about}</p>
                {#if aboutAttribution}<small class="meta-note">{aboutAttribution}</small>{/if}
              {/if}
              {#each facts as [label, value] (label)}
                <div class="fact">
                  <span>{label}</span>
                  {#if isLinkValue(value)}
                    <button type="button" class="fact-link" onclick={() => openUrl(value).catch(() => {})}>{value}</button>
                  {:else}
                    <b>{value}</b>
                  {/if}
                </div>
              {/each}
              <label class="field"><span>{tr("Verjaardag", "Birthday")}</span><input type="date" bind:value={birthday} onchange={savePerson} aria-label={tr("Verjaardag", "Birthday")} /></label>
              <textarea rows="2" bind:value={note} onblur={savePerson} placeholder={tr("Een notitie voor jezelf", "A note for yourself")} aria-label={tr("Notitie", "Note")}></textarea>
            </div>
          </div>
        {/if}

        {#if groups.length}
          <div class="section">
            <span class="label">{tr("{n} gemeenschappelijke groepen", "{n} groups in common", { n: groups.length })}</span>
            <div class="card">
              {#each allGroups ? groups : groups.slice(0, GROUPS_SHOWN) as g (g.key)}
                <button type="button" class="row group" onclick={() => { onclose(); onopenchat?.(g.key); }}>
                  <ChatFace id={g.key} app={g.app} name={g.name} size={30} badge={false} />
                  <span class="gtext"><strong>{g.name}</strong><small>{g.members.join(", ")}</small></span>
                  <Ico name="chevron-right" size={12} />
                </button>
              {/each}
              {#if groups.length > GROUPS_SHOWN}
                <button type="button" class="row" onclick={() => (allGroups = !allGroups)}>
                  <Ico name={allGroups ? "chevron-up" : "chevron-down"} size={14} /><span>{allGroups ? tr("Toon minder", "Show less") : tr("Alles tonen", "Show all")}</span>
                </button>
              {/if}
            </div>
          </div>
        {/if}

        <div class="section">
          <span class="label">{tr("Chat", "Chat")}</span>
          <div class="card">
            {#each rows as r (r.label)}
              {#if r.onselect}
                <button type="button" class="row" class:danger={r.destructive} onclick={() => { r.onselect?.(); onclose(); }}>
                  {#if r.icon}<Ico name={r.icon} size={14} />{/if}
                  <span>{r.label}{#if r.detail}<em class="row-detail"> · {r.detail}</em>{/if}</span>
                </button>
              {:else}
                <div class="row static">
                  {#if r.icon}<Ico name={r.icon} size={14} />{/if}<span>{r.label}</span>
                </div>
              {/if}
            {/each}
            {#if allBubbles.length}
              <button type="button" class="row" onclick={exportChat}><Ico name="download" size={14} /><span>{tr("Exporteer chat", "Export chat")}</span></button>
            {/if}
            <!-- No chat app lets another app block or report someone: that stays in the app. -->
            {#if !entry.isGroup}
              <button type="button" class="row danger" onclick={() => { onclose(); activeCall.openApp(entry.app); }}><Ico name="hand" size={14} /><span>{tr("Blokkeer of rapporteer in {app}", "Block or report in {app}", { app })}</span></button>
            {/if}
          </div>
        </div>
      </div>
    {/if}
  </div>
</div>

<style>
  .scrim { position: fixed; inset: 0; z-index: 50; }
  .panel { position: fixed; width: 360px; max-height: min(620px, 82vh); display: flex; flex-direction: column; overflow: hidden; box-sizing: border-box; background: var(--menu); border: 1px solid var(--line2); border-radius: var(--radius-panel); box-shadow: var(--shadow-popover); }
  .panel.shared-open { height: min(560px, 82vh); }
  .info-scroll { overflow-y: auto; display: flex; flex-direction: column; gap: var(--space-12); padding: var(--space-12); }
  .identity { display: flex; flex-direction: column; align-items: center; gap: var(--space-4); text-align: center; padding-top: var(--space-4); }
  .identity strong { font: var(--text-heading); color: var(--paper); user-select: text; }
  .sub { font: var(--text-detail); color: var(--text3); user-select: text; }
  .group-size { font: var(--text-caption); color: var(--text2); }
  .tiles { display: flex; gap: var(--space-8); }
  .tile { flex: 1; min-width: 0; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: var(--space-4); padding: var(--space-8) var(--space-4); border: 1px solid var(--line); border-radius: var(--radius-card); background: var(--smoke); color: var(--paper); font: var(--text-caption); }
  .tile span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; max-width: 100%; }
  .tile:hover:not(:disabled) { background: var(--row-hover); }
  .section { display: flex; flex-direction: column; gap: var(--space-6); }
  .label { font: var(--text-label); color: var(--text2); }
  .card { display: flex; flex-direction: column; border-radius: var(--radius-card); background: var(--smoke); overflow: hidden; }
  .shared-row { width: 100%; }
  .row-grow { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .count-val { font: var(--text-detail); color: var(--text3); font-variant-numeric: tabular-nums; }
  .preview-strip { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: var(--space-4); padding: 0 var(--space-8) var(--space-8); }
  .preview-tile { position: relative; aspect-ratio: 1; padding: 0; border: 0; border-radius: var(--radius-chip); overflow: hidden; background: var(--graphite); color: var(--text3); display: grid; place-items: center; }
  .preview-tile img { width: 100%; height: 100%; object-fit: cover; display: block; }
  .preview-tile:hover { opacity: 0.9; }
  .mini-badge { position: absolute; left: var(--space-2); bottom: var(--space-2); display: inline-flex; align-items: center; padding: var(--space-2) var(--space-4); border-radius: var(--radius-chip); background: color-mix(in srgb, var(--ink) 78%, transparent); color: var(--paper); font: var(--text-caption); }
  .chips { display: flex; flex-wrap: wrap; gap: var(--space-6); padding: 0 var(--space-8) var(--space-8); }
  .chip { display: inline-flex; align-items: center; gap: var(--space-4); padding: var(--space-4) var(--space-8); border: 1px solid var(--line); border-radius: 999px; background: var(--panel); color: var(--text2); font: var(--text-caption); }
  .chip:hover { color: var(--paper); background: var(--row-hover); }
  .members { max-height: 180px; overflow-y: auto; padding: var(--space-4) 0; }
  .member { display: flex; align-items: center; gap: var(--space-8); padding: var(--space-4) var(--space-12); font: var(--text-control); font-weight: 400; color: var(--text-strong); }
  .row { display: flex; align-items: center; gap: var(--space-8); padding: var(--space-8) var(--space-12); border: 0; border-radius: 0; background: transparent; text-align: left; font: var(--text-control); font-weight: 400; color: var(--paper); }
  .row + .row { border-top: 1px solid var(--separator); }
  .row:hover:not(:disabled):not(.static) { background: var(--row-hover); border-color: var(--separator); }
  .row.static { color: var(--text3); font: var(--text-label); }
  .row.danger { color: var(--coral); }
  .row-detail { font-style: normal; font: var(--text-detail); color: var(--text3); }
  .text { padding: var(--space-8) var(--space-12); gap: var(--space-4); }
  .text p, .bio { margin: 0; font: var(--text-body); color: var(--paper); user-select: text; white-space: pre-wrap; }
  .meta-note { font: var(--text-caption); color: var(--text3); }
  .rules { display: flex; flex-direction: column; gap: var(--space-4); font: var(--text-detail); color: var(--text2); }
  .member em { margin-left: auto; font-style: normal; font: var(--text-caption); color: var(--mint); }
  .fact { display: flex; flex-direction: column; gap: var(--space-2); }
  .fact span { font: var(--text-caption); color: var(--text3); }
  .fact b { font: var(--text-control); font-weight: 400; color: var(--paper); user-select: text; word-break: break-word; }
  .fact-link { padding: 0; border: 0; background: transparent; text-align: left; font: var(--text-control); font-weight: 400; color: var(--blue); word-break: break-all; }
  .fact-link:hover { text-decoration: underline; }
  .row.group { gap: var(--space-12); }
  .gtext { display: flex; flex-direction: column; flex: 1; min-width: 0; }
  .gtext strong { font: var(--text-control); color: var(--paper); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .gtext small { font: var(--text-caption); color: var(--text3); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .person { padding: var(--space-8) var(--space-12); gap: var(--space-8); }
  .field { display: flex; align-items: center; justify-content: space-between; gap: var(--space-8); font: var(--text-control); font-weight: 400; color: var(--paper); }
  .field input { width: auto; }
  .person textarea { resize: vertical; min-height: 40px; font: var(--text-detail); }
</style>
