<!-- An embedded app beside the chat (`EmbeddedAppPane` on the Mac): its header with Ask Nook, reload, open in Nook's
     browser or default browser, and close, over the app frame. -->
<script lang="ts">
  import { openUrl } from "@tauri-apps/plugin-opener";
  import { tr } from "../lib/i18n.svelte";
  import { nook } from "../lib/state.svelte";
  import { toolsApi } from "../lib/workspace/api";
  import { toast } from "../lib/toast.svelte";
  import type { ChatSideApp } from "../lib/chat-split";
  import Ico from "./ui/Ico.svelte";
  import { tip } from "./ui/tip";

  let {
    app,
    onopenbrowser,
    onask,
    onclose,
  }: {
    app: ChatSideApp;
    onopenbrowser?: (url: string) => void;
    onask?: (app: ChatSideApp) => void;
    onclose: () => void;
  } = $props();

  let reloadCount = $state(0);
  const canUseNookBrowser = $derived(!!nook.info?.capabilities.terminals);

  function reload() {
    reloadCount += 1;
  }

  async function openInNookBrowser() {
    try {
      await toolsApi.go(app.url);
      onopenbrowser?.(app.url);
    } catch (e) {
      toast.error(tr("Kon de pagina niet in de browser van Nook openen", "Could not open page in Nook's browser"), e);
    }
  }

  function openExternal() {
    openUrl(app.url).catch((e) => {
      toast.error(tr("Kon de koppeling niet openen", "Could not open link"), e);
    });
  }
</script>

<div class="chat-app">
  <header class="head" data-tauri-drag-region>
    <span class="title" title={app.url}>
      <Ico name={app.symbol} size={14} />
      <span class="label">{app.title}</span>
    </span>
    <span class="spacer" data-tauri-drag-region></span>
    {#if onask}
      <button
        type="button"
        class="ghost ask-btn"
        onclick={() => onask(app)}
        use:tip={tr("Vraag Nook iets over {app}", "Ask Nook about {app}", { app: app.title })}
      >
        <Ico name="sparkles" size={13} />
        <span>{tr("Vraag Nook", "Ask Nook")}</span>
      </button>
    {/if}
    <button
      type="button"
      class="ghost icon-button"
      onclick={reload}
      use:tip={tr("Herladen", "Reload")}
      aria-label={tr("Herladen", "Reload")}
    >
      <Ico name="refresh-cw" size={14} />
    </button>
    {#if canUseNookBrowser}
      <button
        type="button"
        class="ghost icon-button"
        onclick={openInNookBrowser}
        use:tip={tr("Open in de browser van Nook", "Open in Nook's browser")}
        aria-label={tr("Open in de browser van Nook", "Open in Nook's browser")}
      >
        <Ico name="globe" size={14} />
      </button>
    {/if}
    <button
      type="button"
      class="ghost icon-button"
      onclick={openExternal}
      use:tip={tr("Open in browser", "Open in browser")}
      aria-label={tr("Open in browser", "Open in browser")}
    >
      <Ico name="external-link" size={14} />
    </button>
    <button
      type="button"
      class="ghost icon-button"
      onclick={onclose}
      use:tip={tr("App sluiten", "Close app")}
      aria-label={tr("App sluiten", "Close app")}
    >
      <Ico name="x" size={14} />
    </button>
  </header>

  <div class="frame-wrap">
    {#key `${app.id}:${app.url}:${reloadCount}`}
      <iframe
        class="frame"
        src={app.url}
        title={app.title}
        sandbox="allow-scripts allow-same-origin allow-forms allow-popups allow-popups-to-escape-sandbox allow-downloads"
        referrerpolicy="no-referrer"
      ></iframe>
    {/key}
  </div>

  <footer class="foot">
    <span class="note">
      {tr("Laadt deze site niet in een deelvenster?", "Site refusing to load in a split pane?")}
    </span>
    <span class="foot-actions">
      {#if canUseNookBrowser}
        <button type="button" class="link-btn" onclick={openInNookBrowser}>
          {tr("Browser van Nook", "Nook's browser")}
        </button>
      {/if}
      <button type="button" class="link-btn" onclick={openExternal}>
        {tr("Standaardbrowser", "Default browser")}
      </button>
    </span>
  </footer>
</div>

<style>
  .chat-app { display: flex; flex-direction: column; height: 100%; min-height: 0; min-width: 0; background: var(--canvas); }
  .head { display: flex; align-items: center; gap: var(--space-4); min-height: 52px; padding: 0 var(--space-12); border-bottom: 1px solid var(--border); flex: none; }
  .title { display: inline-flex; align-items: center; gap: var(--space-6); font: var(--text-control); font-weight: 600; color: var(--paper); min-width: 0; }
  .label { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .spacer { flex: 1; }
  .ask-btn { display: inline-flex; align-items: center; gap: var(--space-4); height: 26px; padding: 0 var(--space-8); border: 0; border-radius: var(--radius-control); font: var(--text-detail); color: var(--text2); flex: none; }
  .ask-btn:hover { background: var(--row-hover); color: var(--paper); }
  .icon-button { display: grid; place-items: center; width: 26px; height: 26px; padding: 0; flex: none; border: 0; border-radius: var(--radius-control); color: var(--text2); }
  .icon-button:hover { background: var(--row-hover); color: var(--paper); }
  .frame-wrap { flex: 1; min-height: 0; display: flex; background: var(--surface); }
  .frame { flex: 1; width: 100%; height: 100%; border: 0; background: var(--canvas); }
  .foot { display: flex; align-items: center; justify-content: space-between; gap: var(--space-8); padding: var(--space-6) var(--space-12); border-top: 1px solid var(--hairline); flex: none; }
  .note { font: var(--text-detail); color: var(--text3); min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .foot-actions { display: inline-flex; align-items: center; gap: var(--space-8); flex: none; }
  .link-btn { padding: 0; border: 0; background: transparent; font: var(--text-detail); color: var(--text2); cursor: pointer; }
  .link-btn:hover { color: var(--paper); text-decoration: underline; }
</style>
