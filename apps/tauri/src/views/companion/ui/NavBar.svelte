<script lang="ts">
  // A pushed screen's bar (the iPhone's navigation bar): back on the left, a title in the middle, buttons on the right.
  // The title never runs under the buttons (`BarTitle` on the iPhone): the sides are as wide as the busier one while the
  // title fits, so it stays centered; a longer title takes what is left between the buttons and ends in "…". Titles in
  // `center` keep `min-width: 0` and `max-width: 100%` on what they truncate.
  import type { Snippet } from "svelte";
  import { tr } from "../../../lib/i18n.svelte";
  import Ico from "../../../components/ui/Ico.svelte";
  let { onback, center, trailing, tint }: { onback: () => void; center: Snippet; trailing?: Snippet; tint?: string } = $props();
</script>

<header style:background={tint}>
  <span class="side"><button class="back press" onclick={onback} aria-label={tr("Terug", "Back")}><Ico name="chevron-left" size={26} stroke={2.4} /></button></span>
  <div class="center">{@render center()}</div>
  <span class="side trailing">{@render trailing?.()}</span>
</header>

<style>
  /* The two sides share what the title leaves (1fr each, never less than their buttons), so a short title sits in the
     middle and a long one stops at the buttons on either side. */
  header { display: grid; grid-template-columns: minmax(max-content, 1fr) minmax(0, max-content) minmax(max-content, 1fr); align-items: center; column-gap: 4px; min-height: 52px; padding: 0 4px; background: rgba(0, 0, 0, 0.85); backdrop-filter: blur(20px); -webkit-backdrop-filter: blur(20px); border-bottom: 0.5px solid var(--hairline); position: relative; z-index: 2; }
  .side { display: flex; align-items: center; min-width: 44px; }
  .back { width: 44px; height: 44px; display: inline-flex; align-items: center; justify-content: center; color: var(--paper); }
  .center { min-width: 0; max-width: 420px; display: flex; justify-content: center; overflow: hidden; }
  .center > :global(*) { min-width: 0; max-width: 100%; }
  .trailing { justify-content: flex-end; }
</style>
