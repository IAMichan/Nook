<!-- Nook's own browser beside the chat (`NookTab.browserPane` on the Mac): the same browser controls as Agents › Browser
     with a compact pane header and close button. -->
<script lang="ts">
  import { tr } from "../lib/i18n.svelte";
  import Browser from "../views/workspace/Browser.svelte";
  import Ico from "./ui/Ico.svelte";
  import { tip } from "./ui/tip";

  let { onclose }: { onclose: () => void } = $props();
</script>

<div class="chat-browser">
  <header class="head" data-tauri-drag-region>
    <span class="title">
      <Ico name="globe" size={14} />
      <span>{tr("Browser", "Browser")}</span>
    </span>
    <span class="spacer" data-tauri-drag-region></span>
    <button
      type="button"
      class="ghost icon-button"
      onclick={onclose}
      use:tip={tr("Browser sluiten", "Close browser")}
      aria-label={tr("Browser sluiten", "Close browser")}
    >
      <Ico name="x" size={14} />
    </button>
  </header>
  <div class="body">
    <Browser />
  </div>
</div>

<style>
  .chat-browser { display: flex; flex-direction: column; height: 100%; min-height: 0; min-width: 0; }
  .head { display: flex; align-items: center; gap: var(--space-8); min-height: 52px; padding: 0 var(--space-12); border-bottom: 1px solid var(--border); flex: none; }
  .title { display: inline-flex; align-items: center; gap: var(--space-6); font: var(--text-control); font-weight: 600; color: var(--paper); flex: none; }
  .spacer { flex: 1; }
  .icon-button { display: grid; place-items: center; width: 26px; height: 26px; padding: 0; flex: none; border: 0; border-radius: var(--radius-control); color: var(--text2); }
  .icon-button:hover { background: var(--row-hover); color: var(--paper); }
  .body { flex: 1; min-height: 0; padding: var(--space-10) var(--space-12); overflow-y: auto; display: flex; flex-direction: column; }
</style>
