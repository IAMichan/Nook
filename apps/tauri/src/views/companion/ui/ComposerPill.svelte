<script lang="ts">
  // A quiet choice under the composer's text (`ComposerPill`): an optional mark, a word, and a chevron when it opens a
  // menu. One that opens a menu sits on a faint fill, so on a phone (no pointer to light it) it reads as something to
  // tap; it is a finger high.
  import type { Snippet } from "svelte";
  import Ico from "../../../components/ui/Ico.svelte";
  let { label, icon, lead, chevron = true, on = false, tint, onclick }: {
    label: string; icon?: string; lead?: Snippet; chevron?: boolean; on?: boolean; tint?: string; onclick: (e: MouseEvent) => void;
  } = $props();
</script>

<button class="pill press" class:on class:menu={chevron} style:color={tint} onclick={(e) => { e.stopPropagation(); onclick(e); }}>
  {#if lead}{@render lead()}{:else if icon}<Ico name={icon} size={13} stroke={2} />{/if}
  <span class="label">{label}</span>
  {#if chevron}<span class="chev"><Ico name="chevron-down" size={10} stroke={3} /></span>{/if}
</button>

<style>
  /* 30 px of fill in a 44 px touch target: the fill is drawn by ::before so the target stays transparent. */
  .pill { position: relative; isolation: isolate; display: inline-flex; align-items: center; gap: 6px; padding: 0 12px; height: 44px; font: var(--pt-label) !important; color: var(--text2); background: transparent !important; white-space: nowrap; min-width: 0; max-width: 220px; }
  .pill::before { content: ""; position: absolute; z-index: -1; left: 0; right: 0; top: 7px; bottom: 7px; border-radius: 8px; background: transparent; pointer-events: none; }
  .pill.menu::before { background: color-mix(in srgb, var(--paper) 6%, transparent); }
  .pill.on::before { background: var(--smoke); }
  .pill.on { color: var(--paper); }
  .label { overflow: hidden; text-overflow: ellipsis; }
  .chev { opacity: 0.6; display: inline-flex; }
</style>
