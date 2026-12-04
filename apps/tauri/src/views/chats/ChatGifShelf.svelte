<script lang="ts" module>
  // Fallback list of GIPHY GIFs sent lately when the native sticker store is unavailable (browser preview mode).
  export interface SentGif { id: string; preview: string; file: string; title: string }
  const RECENT = "chats.recentGifs";
  export function recentGifs(): SentGif[] {
    try {
      return JSON.parse(localStorage.getItem(RECENT) ?? "[]") as SentGif[];
    } catch {
      return [];
    }
  }
  export function rememberGif(gif: SentGif) {
    const list = [gif, ...recentGifs().filter((g) => g.id !== gif.id)].slice(0, 24);
    try {
      localStorage.setItem(RECENT, JSON.stringify(list));
    } catch {
      // Storage unavailable.
    }
  }
</script>

<script lang="ts">
  // GIFs and stickers above the chat's field (`ChatGIFShelf`, `ChatStickerShelf` on the Mac):
  // - `gifs`: GIPHY's trending GIFs when opened and a live search; clicking fetches the file from GIPHY and sends it
  //   as a GIF (`gif_playback` on WhatsApp, `type: "gif"` on the helper).
  // - `stickers`: the stickers and GIFs you sent lately (`StickerStore`) first, then the stickers (and GIFs) that came
  //   in this chat, newest first; one click sends a sticker as a sticker and a GIF as a GIF. Footer buttons pick a
  //   sticker or a GIF from a file on disk.
  import { invoke } from "@tauri-apps/api/core";
  import { ALL_OUTGOING_KINDS, type OutgoingKind } from "../../lib/chats-list";
  import { tr } from "../../lib/i18n.svelte";
  import Ico from "../../components/ui/Ico.svelte";
  import IconButton from "../../components/ui/IconButton.svelte";
  import SearchField from "../../components/ui/SearchField.svelte";
  import Spinner from "../../components/ui/Spinner.svelte";

  interface Gif { id: string; title: string; preview: string; width: number | null; height: number | null; file: string }
  interface StickerShelfItem { id: string; name: string; preview: string; gif: boolean; isVideo: boolean }

  let { kind, chatKey = "", sends = ALL_OUTGOING_KINDS, onsend, onfile, onclose, onsettings }: {
    kind: "gifs" | "stickers";
    chatKey?: string;
    sends?: OutgoingKind[];
    onsend: (name: string, mime: string, base64: string, kind: "gif" | "sticker") => Promise<void>;
    onfile: (files: FileList | null, kind?: "gif" | "sticker") => void;
    onclose: () => void;
    onsettings: () => void;
  } = $props();

  let query = $state("");
  let gifs = $state<Gif[]>([]);
  let stickers = $state<StickerShelfItem[]>([]);
  let fallbackGifs = $state<SentGif[]>([]);
  let problem = $state<string | null>(null);
  let loading = $state(false);
  let fetching = $state<string | null>(null);
  let gifPicker = $state<HTMLInputElement | null>(null);
  let stickerPicker = $state<HTMLInputElement | null>(null);

  const canSendGif = $derived(sends.includes("gif"));
  const canSendSticker = $derived(sends.includes("sticker"));

  // A newer search wins: the answer to an older one is dropped.
  let asked = 0;
  $effect(() => {
    if (kind !== "gifs") return;
    const words = query;
    const mine = ++asked;
    const timer = setTimeout(async () => {
      loading = true;
      try {
        const page = await invoke<{ gifs: Gif[]; problem: string | null }>("chat_gifs", { query: words, offset: 0 });
        if (mine !== asked) return;
        gifs = page.gifs;
        problem = page.problem;
      } catch (e) {
        if (mine === asked) problem = String(e);
      } finally {
        if (mine === asked) loading = false;
      }
    }, words ? 300 : 0);
    return () => clearTimeout(timer);
  });

  // Load remembered stickers/GIFs and this chat's incoming stickers whenever the sticker shelf opens or switches chat.
  let stickerReq = 0;
  $effect(() => {
    if (kind !== "stickers") return;
    const key = chatKey;
    const mine = ++stickerReq;
    loading = true;
    problem = null;
    invoke<StickerShelfItem[]>("chat_stickers", { key })
      .then((items) => {
        if (mine !== stickerReq) return;
        stickers = items;
        fallbackGifs = items.length ? [] : recentGifs();
      })
      .catch(() => {
        if (mine !== stickerReq) return;
        stickers = [];
        fallbackGifs = recentGifs();
      })
      .finally(() => {
        if (mine === stickerReq) loading = false;
      });
  });

  const visibleStickers = $derived(
    stickers.filter((item) => (item.gif ? canSendGif : canSendSticker)),
  );
  const visibleFallbackGifs = $derived(canSendGif ? fallbackGifs : []);

  async function pickGif(gif: { id: string; preview: string; file: string; title: string }) {
    if (fetching) return;
    fetching = gif.id;
    try {
      const file = await invoke<{ name: string; mime: string; base64: string }>("chat_gif_file", { file: gif.file });
      await onsend(file.name, file.mime, file.base64, "gif");
      rememberGif({ id: gif.id, preview: gif.preview, file: gif.file, title: gif.title });
      onclose();
    } catch (e) {
      problem = String(e);
    } finally {
      fetching = null;
    }
  }

  async function pickSticker(item: StickerShelfItem) {
    if (fetching) return;
    fetching = item.id;
    try {
      const file = await invoke<{ name: string; mime: string; base64: string; gif: boolean }>("chat_sticker_file", {
        key: chatKey,
        id: item.id,
      });
      await onsend(file.name, file.mime, file.base64, file.gif ? "gif" : "sticker");
      onclose();
    } catch (e) {
      problem = String(e);
    } finally {
      fetching = null;
    }
  }
</script>

<div class="panel" role="dialog" aria-label={kind === "gifs" ? tr("GIF", "GIF") : tr("Stickers en GIF's", "Stickers and GIFs")}>
  <div class="head">
    <Ico name={kind === "gifs" ? "file-video" : "smile"} size={13} />
    <span class="title">{kind === "gifs" ? tr("GIF", "GIF") : tr("Stickers en GIF's", "Stickers and GIFs")}</span>
    <IconButton title={tr("Sluiten", "Close")} size={22} onclick={onclose}><Ico name="x" size={11} stroke={2.4} /></IconButton>
  </div>
  {#if kind === "gifs"}
    <div class="search"><SearchField bind:value={query} placeholder={tr("Zoek GIF's op GIPHY", "Search GIPHY")} /></div>
  {/if}
  {#if kind === "stickers"}
    {#if loading && !visibleStickers.length && !visibleFallbackGifs.length}
      <div class="note"><Spinner /></div>
    {:else if !visibleStickers.length && !visibleFallbackGifs.length}
      <p class="note">{tr("Nog geen stickers of GIF's. Kies er een uit een bestand; wat je verstuurt, staat hier de volgende keer.", "No stickers or GIFs yet. Pick one from a file; the ones you send show here next time.")}</p>
    {:else if visibleStickers.length}
      <div class="grid stickers-grid">
        {#each visibleStickers as item (item.id)}
          <button
            class="cell sticker-cell"
            title={item.gif ? tr("GIF", "GIF") : tr("Sticker", "Sticker")}
            aria-label={item.gif ? tr("GIF", "GIF") : tr("Sticker", "Sticker")}
            disabled={!!fetching}
            onclick={() => pickSticker(item)}
          >
            {#if item.isVideo}
              <video src={item.preview} autoplay loop muted playsinline></video>
            {:else}
              <img src={item.preview} alt="" loading="lazy" />
            {/if}
            {#if fetching === item.id}<span class="busy"><Spinner /></span>{/if}
          </button>
        {/each}
      </div>
    {:else}
      <div class="grid">
        {#each visibleFallbackGifs as g (g.id)}
          <button class="cell" title={g.title || tr("GIF", "GIF")} aria-label={g.title || tr("GIF", "GIF")} disabled={!!fetching} onclick={() => pickGif(g)}>
            <img src={g.preview} alt="" loading="lazy" />
            {#if fetching === g.id}<span class="busy"><Spinner /></span>{/if}
          </button>
        {/each}
      </div>
    {/if}
    {#if problem}<p class="note">{problem}</p>{/if}
  {:else if problem && !gifs.length}
    <p class="note">{problem}</p>
    {#if !loading}<button class="small-ghost" onclick={onsettings}>{tr("GIPHY-sleutel toevoegen", "Add GIPHY key")}</button>{/if}
  {:else if loading && !gifs.length}
    <div class="note"><Spinner /></div>
  {:else}
    <div class="grid">
      {#each gifs as g (g.id)}
        <button class="cell" title={g.title || tr("GIF", "GIF")} aria-label={g.title || tr("GIF", "GIF")} disabled={!!fetching} onclick={() => pickGif(g)}>
          <img src={g.preview} alt="" loading="lazy" />
          {#if fetching === g.id}<span class="busy"><Spinner /></span>{/if}
        </button>
      {/each}
    </div>
  {/if}
  <div class="foot">
    <div class="foot-actions">
      {#if kind === "stickers" && canSendSticker}
        <button class="small-ghost" onclick={() => stickerPicker?.click()}>{tr("Sticker uit bestand…", "Sticker from file…")}</button>
        <input
          class="hidden"
          type="file"
          accept="image/webp,image/png,image/jpeg,image/gif,image/*"
          bind:this={stickerPicker}
          onchange={(e) => {
            onfile((e.currentTarget as HTMLInputElement).files, "sticker");
            (e.currentTarget as HTMLInputElement).value = "";
            onclose();
          }}
        />
      {/if}
      {#if canSendGif}
        <button class="small-ghost" onclick={() => gifPicker?.click()}>{tr("GIF uit bestand…", "GIF from file…")}</button>
        <input
          class="hidden"
          type="file"
          accept="image/gif,video/mp4,video/quicktime"
          bind:this={gifPicker}
          onchange={(e) => {
            onfile((e.currentTarget as HTMLInputElement).files, "gif");
            (e.currentTarget as HTMLInputElement).value = "";
            onclose();
          }}
        />
      {/if}
    </div>
    {#if kind === "gifs"}<span class="powered">{tr("Powered by GIPHY", "Powered by GIPHY")}</span>{/if}
  </div>
</div>

<style>
  .panel { display: flex; flex-direction: column; gap: var(--space-6); padding: var(--space-8); border: 1px solid var(--field-stroke); border-radius: var(--radius-sheet); background: var(--composer-tray); }
  .head { display: flex; align-items: center; gap: var(--space-6); color: var(--text2); }
  .title { flex: 1; font: var(--text-label); color: var(--paper); }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(92px, 1fr)); gap: var(--space-4); max-height: 220px; overflow-y: auto; }
  .stickers-grid { grid-template-columns: repeat(auto-fill, minmax(64px, 1fr)); max-height: 200px; }
  .cell { position: relative; padding: 0; height: 80px; border: 0; border-radius: var(--radius-control); overflow: hidden; background: var(--surface); }
  .sticker-cell { height: 64px; padding: var(--space-4); background: transparent; }
  .cell img, .cell video { width: 100%; height: 100%; object-fit: cover; display: block; }
  .sticker-cell img, .sticker-cell video { object-fit: contain; }
  .cell:hover:not(:disabled) { outline: 2px solid var(--mint); }
  .busy { position: absolute; inset: 0; display: grid; place-items: center; background: color-mix(in srgb, var(--ink) 50%, transparent); color: var(--paper); }
  .note { margin: 0; font: var(--text-detail); color: var(--text3); }
  .foot { display: flex; align-items: center; justify-content: space-between; gap: var(--space-6); }
  .foot-actions { display: flex; align-items: center; gap: var(--space-4); flex-wrap: wrap; }
  .powered { font: var(--text-detail); color: var(--text3); }
  .small-ghost { height: 26px; padding: 0 var(--space-8); border: 0; border-radius: var(--radius-control); background: transparent; color: var(--text2); font: var(--text-label); white-space: nowrap; align-self: flex-start; }
  .small-ghost:hover { background: var(--row-hover); color: var(--paper); }
  .hidden { display: none; }
</style>
