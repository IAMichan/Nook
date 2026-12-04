<script lang="ts">
  // "Media, links and docs" of a chat (`ChatsSharedPage` on the Mac), rendered inside ChatInfo: month-grouped 4-column
  // media grid, links with live previews and copy/open actions, and documents/audio files, plus loading older history.
  import { openUrl } from "@tauri-apps/plugin-opener";
  import { appName, type Bubble, type ChatEntry } from "../../lib/chats-list";
  import { chatsApi } from "../../lib/connectors";
  import { groupByMonth, isVideoUrl, shortLink, type SharedFile, type SharedItems, type SharedSection } from "../../lib/chat-shared";
  import { locale as appLocale, tr } from "../../lib/i18n.svelte";
  import Ico from "../../components/ui/Ico.svelte";

  type LinkPreview = { title: string | null; image: string | null; video: boolean };
  const previewCache = new Map<string, LinkPreview | null>();

  let {
    entry,
    items,
    section = $bindable<SharedSection>("media"),
    previews = {},
    canLoadOlder = false,
    onloadolder,
    onopenfile,
    onback,
  }: {
    entry: ChatEntry;
    items: SharedItems;
    section?: SharedSection;
    previews?: Record<string, { image: string | null }>;
    canLoadOlder?: boolean;
    onloadolder?: () => Promise<boolean>;
    onopenfile: (message: Bubble) => void;
    onback: () => void;
  } = $props();

  const app = $derived(appName(entry.app));
  const loc = $derived(appLocale());
  const dayFmt = $derived(new Intl.DateTimeFormat(loc, { day: "numeric", month: "short", year: "numeric" }));

  let loadingOlder = $state(false);
  let copiedUrl = $state<string | null>(null);
  let linkPreviews = $state<Record<string, LinkPreview | null>>({});

  // Fetch link previews once per unique URL when viewing the Links tab.
  $effect(() => {
    if (section !== "links") return;
    let cancelled = false;
    for (const link of items.links) {
      if (link.url in linkPreviews) continue;
      if (previewCache.has(link.url)) {
        linkPreviews = { ...linkPreviews, [link.url]: previewCache.get(link.url) ?? null };
        continue;
      }
      chatsApi
        .linkPreview(link.url)
        .then((p) => {
          previewCache.set(link.url, p);
          if (!cancelled) linkPreviews = { ...linkPreviews, [link.url]: p };
        })
        .catch(() => {
          previewCache.set(link.url, null);
          if (!cancelled) linkPreviews = { ...linkPreviews, [link.url]: null };
        });
    }
    return () => { cancelled = true; };
  });

  const now = $derived(new Date());
  const thisMonth = $derived(tr("Deze maand", "This month"));
  const mediaMonths = $derived(groupByMonth(items.media, (f) => f.date, now, thisMonth, loc));
  const linkMonths = $derived(groupByMonth(items.links, (l) => l.date, now, thisMonth, loc));
  const docMonths = $derived(groupByMonth(items.docs, (f) => f.date, now, thisMonth, loc));

  const sectionCount = $derived(
    section === "media" ? items.media.length : section === "links" ? items.links.length : items.docs.length,
  );

  function who(m: Bubble): string {
    if (m.fromMe) return tr("Jij", "You");
    return m.sender || entry.name;
  }

  function docName(file: SharedFile): string {
    const raw = file.message.media.name?.trim();
    if (raw) return raw;
    return file.kind === "audio" ? tr("Audio", "Audio") : tr("Bestand", "File");
  }

  function docDetails(file: SharedFile): string {
    const parts = [who(file.message), dayFmt.format(file.date)];
    const name = file.message.media.name ?? "";
    const dot = name.lastIndexOf(".");
    if (dot > 0 && dot < name.length - 1) {
      parts.push(name.slice(dot + 1).toUpperCase());
    }
    return parts.join(" · ");
  }

  async function copyLink(url: string, e: MouseEvent) {
    e.stopPropagation();
    try {
      await navigator.clipboard.writeText(url);
      copiedUrl = url;
      setTimeout(() => {
        if (copiedUrl === url) copiedUrl = null;
      }, 1500);
    } catch {
      // Clipboard unavailable.
    }
  }

  async function loadMore() {
    if (!onloadolder || loadingOlder) return;
    loadingOlder = true;
    try {
      await onloadolder();
    } finally {
      loadingOlder = false;
    }
  }

  const tabs: { id: SharedSection; label: () => string }[] = [
    { id: "media", label: () => tr("Media", "Media") },
    { id: "links", label: () => tr("Links", "Links") },
    { id: "docs", label: () => tr("Docs", "Docs") },
  ];
</script>

<div class="shared-page">
  <div class="bar">
    <button class="back" type="button" onclick={onback} aria-label={tr("Terug", "Back")} title={tr("Terug", "Back")}>
      <Ico name="chevron-left" size={16} />
    </button>
    <div class="segmented" role="tablist" aria-label={tr("Media, links en docs", "Media, links and docs")}>
      {#each tabs as tab (tab.id)}
        <button
          type="button"
          role="tab"
          aria-selected={section === tab.id}
          class="seg"
          class:active={section === tab.id}
          onclick={() => (section = tab.id)}
        >
          {tab.label()}
        </button>
      {/each}
    </div>
    <span class="spacer" aria-hidden="true"></span>
  </div>

  <div class="body">
    {#if section === "media"}
      {#if !items.media.length}
        <div class="empty">
          <Ico name="image" size={22} />
          <strong>{tr("Nog geen media", "No media yet")}</strong>
          <p>{tr("Foto's, video's, links en bestanden uit deze chat verschijnen hier, zo ver terug als Nook ze uit {app} heeft.", "Photos, videos, links and files shared in this chat show here, as far back as Nook has it from {app}.", { app })}</p>
        </div>
      {:else}
        {#each mediaMonths as group (group.title)}
          <div class="month">
            <span class="month-title">{group.title}</span>
            <div class="grid">
              {#each group.items as file (file.id)}
                {@const img = previews[file.id]?.image ?? null}
                <button
                  type="button"
                  class="tile"
                  onclick={() => onopenfile(file.message)}
                  aria-label={file.kind === "video" ? tr("Video", "Video") : file.kind === "gif" ? tr("GIF", "GIF") : tr("Foto", "Photo")}
                >
                  {#if img}
                    <img src={img} alt="" loading="lazy" />
                  {:else}
                    <span class="fallback"><Ico name={file.kind === "video" ? "video" : "image"} size={16} /></span>
                  {/if}
                  {#if file.kind === "video" || file.kind === "gif"}
                    <span class="badge">
                      {#if file.kind === "video"}
                        <Ico name="play" size={9} fill="currentColor" />
                      {:else}
                        {tr("GIF", "GIF")}
                      {/if}
                    </span>
                  {/if}
                </button>
              {/each}
            </div>
          </div>
        {/each}
      {/if}
    {:else if section === "links"}
      {#if !items.links.length}
        <div class="empty">
          <Ico name="link" size={22} />
          <strong>{tr("Nog geen links", "No links yet")}</strong>
          <p>{tr("Foto's, video's, links en bestanden uit deze chat verschijnen hier, zo ver terug als Nook ze uit {app} heeft.", "Photos, videos, links and files shared in this chat show here, as far back as Nook has it from {app}.", { app })}</p>
        </div>
      {:else}
        {#each linkMonths as group (group.title)}
          <div class="month">
            <span class="month-title">{group.title}</span>
            <div class="card">
              {#each group.items as link (link.id)}
                {@const preview = linkPreviews[link.url]}
                <div class="item-row">
                  <button
                    type="button"
                    class="item-main"
                    title={link.url}
                    onclick={() => openUrl(link.url).catch(() => {})}
                  >
                    <span class="thumb">
                      {#if preview?.image}
                        <img src={preview.image} alt="" loading="lazy" />
                      {:else}
                        <Ico name={preview?.video || isVideoUrl(link.url) ? "video" : "link"} size={14} />
                      {/if}
                    </span>
                    <span class="meta">
                      {#if preview?.title}
                        <strong class="title">{preview.title}</strong>
                      {/if}
                      <span class="url">{shortLink(link.url)}</span>
                      <small>{who(link.message)} · {dayFmt.format(link.date)}</small>
                    </span>
                  </button>
                  <button
                    type="button"
                    class="copy-btn"
                    title={tr("Kopieer link", "Copy link")}
                    aria-label={tr("Kopieer link", "Copy link")}
                    onclick={(e) => copyLink(link.url, e)}
                  >
                    <Ico name={copiedUrl === link.url ? "check" : "copy"} size={13} />
                  </button>
                </div>
              {/each}
            </div>
          </div>
        {/each}
      {/if}
    {:else}
      {#if !items.docs.length}
        <div class="empty">
          <Ico name="file-text" size={22} />
          <strong>{tr("Nog geen docs", "No docs yet")}</strong>
          <p>{tr("Foto's, video's, links en bestanden uit deze chat verschijnen hier, zo ver terug als Nook ze uit {app} heeft.", "Photos, videos, links and files shared in this chat show here, as far back as Nook has it from {app}.", { app })}</p>
        </div>
      {:else}
        {#each docMonths as group (group.title)}
          <div class="month">
            <span class="month-title">{group.title}</span>
            <div class="card">
              {#each group.items as file (file.id)}
                <button type="button" class="item-main doc-row" onclick={() => onopenfile(file.message)}>
                  <span class="doc-thumb">
                    <Ico name={file.kind === "audio" ? "music" : "file-text"} size={15} />
                  </span>
                  <span class="meta">
                    <strong class="title">{docName(file)}</strong>
                    <small>{docDetails(file)}</small>
                  </span>
                </button>
              {/each}
            </div>
          </div>
        {/each}
      {/if}
    {/if}

    <div class="footer">
      {#if sectionCount > 0}
        <span class="count">
          {#if section === "media"}
            {tr("{n} foto's en video's", "{n} photos and videos", { n: sectionCount })}
          {:else if section === "links"}
            {tr("{n} links", "{n} links", { n: sectionCount })}
          {:else}
            {tr("{n} docs", "{n} docs", { n: sectionCount })}
          {/if}
        </span>
      {/if}
      {#if canLoadOlder && onloadolder}
        <button type="button" class="older-btn" disabled={loadingOlder} onclick={loadMore}>
          <Ico name="rotate-ccw" size={12} />
          <span>{tr("Verder terugkijken in {app}", "Look further back in {app}", { app })}</span>
        </button>
      {/if}
    </div>
  </div>
</div>

<style>
  .shared-page { display: flex; flex-direction: column; height: 100%; min-height: 0; }
  .bar { display: flex; align-items: center; gap: var(--space-8); padding: var(--space-8) var(--space-12); border-bottom: 1px solid var(--separator); flex-shrink: 0; }
  .back { width: 26px; height: 26px; display: grid; place-items: center; padding: 0; border: 0; border-radius: var(--radius-control); background: transparent; color: var(--text2); }
  .back:hover { background: var(--row-hover); color: var(--paper); }
  .spacer { width: 26px; flex-shrink: 0; }
  .segmented { flex: 1; display: grid; grid-template-columns: repeat(3, 1fr); gap: var(--space-2); padding: var(--space-2); border-radius: var(--radius-control); background: var(--smoke); }
  .seg { padding: var(--space-4) var(--space-6); border: 0; border-radius: var(--radius-chip); background: transparent; color: var(--text2); font: var(--text-caption); }
  .seg:hover { color: var(--paper); }
  .seg.active { background: var(--panel); color: var(--paper); }

  .body { flex: 1; overflow-y: auto; display: flex; flex-direction: column; gap: var(--space-12); padding: var(--space-12); min-height: 0; }
  .month { display: flex; flex-direction: column; gap: var(--space-6); }
  .month-title { font: var(--text-label); color: var(--text2); }

  .grid { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: var(--space-4); }
  .tile { position: relative; aspect-ratio: 1; padding: 0; border: 0; border-radius: var(--radius-chip); overflow: hidden; background: var(--smoke); color: var(--text3); display: grid; place-items: center; }
  .tile img { width: 100%; height: 100%; object-fit: cover; display: block; }
  .tile:hover { opacity: 0.9; }
  .fallback { display: grid; place-items: center; width: 100%; height: 100%; color: var(--text3); }
  .badge { position: absolute; left: var(--space-4); bottom: var(--space-4); display: inline-flex; align-items: center; gap: var(--space-2); padding: var(--space-2) var(--space-4); border-radius: var(--radius-chip); background: color-mix(in srgb, var(--ink) 78%, transparent); color: var(--paper); font: var(--text-caption); }

  .card { display: flex; flex-direction: column; border-radius: var(--radius-card); background: var(--smoke); overflow: hidden; }
  .item-row { display: flex; align-items: center; }
  .item-row + .item-row, .doc-row + .doc-row { border-top: 1px solid var(--separator); }
  .item-main { flex: 1; min-width: 0; display: flex; align-items: center; gap: var(--space-8); padding: var(--space-8); border: 0; border-radius: 0; background: transparent; text-align: left; color: var(--paper); }
  .item-main:hover { background: var(--row-hover); }
  .thumb { width: 42px; height: 42px; border-radius: var(--radius-control); background: var(--graphite); color: var(--text2); display: grid; place-items: center; overflow: hidden; flex-shrink: 0; }
  .thumb img { width: 100%; height: 100%; object-fit: cover; display: block; }
  .doc-thumb { width: 34px; height: 42px; border-radius: var(--radius-chip); background: var(--graphite); color: var(--text2); display: grid; place-items: center; flex-shrink: 0; }
  .meta { display: flex; flex-direction: column; gap: var(--space-2); min-width: 0; flex: 1; }
  .title { font: var(--text-control); color: var(--paper); overflow: hidden; display: -webkit-box; -webkit-line-clamp: 2; line-clamp: 2; -webkit-box-orient: vertical; }
  .url { font: var(--text-detail); color: var(--blue); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .meta small { font: var(--text-caption); color: var(--text3); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .copy-btn { width: 28px; height: 28px; margin-right: var(--space-6); display: grid; place-items: center; padding: 0; border: 0; border-radius: var(--radius-control); background: transparent; color: var(--text3); flex-shrink: 0; }
  .copy-btn:hover { background: var(--row-hover); color: var(--paper); }

  .empty { display: flex; flex-direction: column; align-items: center; gap: var(--space-6); padding: var(--space-24) var(--space-12); text-align: center; color: var(--text3); }
  .empty strong { font: var(--text-emphasis); color: var(--paper); }
  .empty p { margin: 0; font: var(--text-detail); color: var(--text3); }

  .footer { display: flex; flex-direction: column; align-items: center; gap: var(--space-8); padding-top: var(--space-4); }
  .count { font: var(--text-caption); color: var(--text3); }
  .older-btn { display: inline-flex; align-items: center; gap: var(--space-6); padding: var(--space-6) var(--space-12); border: 1px solid var(--line); border-radius: 999px; background: var(--smoke); color: var(--text2); font: var(--text-label); }
  .older-btn:hover:not(:disabled) { background: var(--row-hover); color: var(--paper); }
  .older-btn:disabled { opacity: 0.6; }
</style>
