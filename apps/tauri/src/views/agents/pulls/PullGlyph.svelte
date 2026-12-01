<script lang="ts">
  // Nook's pull request marks, drawn from the same geometry as the Mac's `PullRequestStateGlyph` and the iPhone's
  // `nook.pr.*` symbols (generated into lib/pull-request-marks.ts by scripts/pull-request-marks.py): open, draft,
  // merged, closed, a conflict and a stack. Takes the color around it; `tinted` gives it the state's own color.
  import { DOT_RADIUS, NODE_RADIUS, PULL_MARKS, type PullMark } from "../../../lib/pull-request-marks";
  let { glyph = "open", size = 14, tinted = false }: { glyph?: PullMark; size?: number; tinted?: boolean } = $props();
  const mark = $derived(PULL_MARKS[glyph] ?? PULL_MARKS.open);
</script>

<svg class="pull-glyph {tinted ? glyph : ''}" width={size} height={size} viewBox="2 2 20 20" fill="none" stroke="currentColor"
  stroke-width={size < 14 ? 2 : 1.75} stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" style="flex:none">
  {#each mark.paths as d}<path {d} />{/each}
  {#each mark.nodes as [cx, cy]}<circle {cx} {cy} r={NODE_RADIUS} />{/each}
  {#each mark.dots as [cx, cy]}<circle {cx} {cy} r={DOT_RADIUS} fill="currentColor" stroke="none" />{/each}
</svg>

<style>
  /* The Mac's state colors (`PullRequestMark.tint`). */
  .open { color: var(--mint); }
  .draft { color: var(--text2); }
  .conflict { color: var(--coral); }
  .merged { color: var(--violet); }
  .closed { color: var(--coral-soft, var(--coral)); }
  .stack { color: var(--amber); }
</style>
