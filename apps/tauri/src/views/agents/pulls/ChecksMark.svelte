<script lang="ts">
  // How a pull request's checks stand, with the Mac's marks (`CheckOutcomeGlyph`, `PullRequestIcon`): filled circles,
  // mint passing, coral failing, grey while they run (running checks wait on CI, not on you). Nothing while unknown.
  import Ico from "../../../components/ui/Ico.svelte";
  import { tr } from "../../../lib/i18n.svelte";
  let { ci, size = 13 }: { ci: string; size?: number } = $props();
</script>

{#if ci === "passing"}<span class="ci pass" title={tr("Checks slagen", "Checks pass")}><Ico name="circle-check" {size} /></span>
{:else if ci === "failing"}<span class="ci fail" title={tr("Checks mislukken", "Checks fail")}><Ico name="circle-x" {size} /></span>
{:else if ci === "pending"}<span class="ci wait" title={tr("Checks lopen", "Checks run")}><Ico name="circle-dot" {size} /></span>{/if}

<style>
  .ci { display: inline-flex; flex: none; }
  .pass { color: var(--mint); }
  .fail { color: var(--coral); }
  .wait { color: var(--text2); }
</style>
