<script lang="ts">
  // "Thinking power" (`ThinkingPowerSlider` on the Mac): one stepped slider over every (model, effort) step of a place in
  // the model picker, light to heavy. A header with signal bars, the model and its effort; the track with a gap between
  // the bands, a tick per step (taller where a model starts) and one thumb, or two in range mode (Auto's lower and
  // upper limit); the band names under the track; and three meters (speed, depth, usage) that follow the drag.
  // With `live` (the shown place is the one in use) a drag picks at every step, so the list and effort column follow;
  // otherwise only the slider follows the pointer and the pick is made on release, so a drag does not switch agents
  // (or hand a session over) at every step. A click and the arrow keys pick at once.
  import { tr } from "../../lib/i18n.svelte";
  import {
    clampRange, modelStarts as modelStartsOf, nearestThumb, stepMeters, tierRanges, tierStarts as tierStartsOf, TIERS,
    type ThinkingStep, type Tier,
  } from "../../lib/thinking-power";

  let {
    steps,
    value = -1,
    range,
    effortLabel = (level: string) => level,
    live = false,
    onchange,
    onrange,
  }: {
    steps: ThinkingStep[];
    /** The chosen step (single mode); -1 when the pick is not on the slider. */
    value?: number;
    /** Range mode (Auto): the lowest and highest step allowed. */
    range?: { lo: number; hi: number };
    effortLabel?: (level: string) => string;
    /** Pick at every step of a drag instead of on release. */
    live?: boolean;
    onchange?: (index: number) => void;
    onrange?: (lo: number, hi: number) => void;
  } = $props();

  const isRange = $derived(!!range);
  const last = $derived(Math.max(0, steps.length - 1));
  const ranges = $derived(tierRanges(steps));
  const gaps = $derived(tierStartsOf(steps).filter((i) => i > 0));
  const modelStartSet = $derived(new Set(modelStartsOf(steps)));

  let track = $state<HTMLDivElement>();
  /** The thumb being dragged and where it is; null when not dragging. */
  let drag = $state<{ thumb: "one" | "lo" | "hi"; index: number } | null>(null);

  const shownValue = $derived(drag?.thumb === "one" ? drag.index : value);
  const shownRange = $derived.by(() => {
    if (!range) return { lo: 0, hi: 0 };
    if (!drag || drag.thumb === "one") return range;
    return drag.thumb === "lo" ? clampRange(Math.min(drag.index, range.hi), range.hi, steps.length) : clampRange(range.lo, Math.max(drag.index, range.lo), steps.length);
  });
  /** The step the header and meters describe: the chosen one, or the upper limit of a range. */
  const focus = $derived<ThinkingStep | undefined>(isRange ? steps[shownRange.hi] : steps[shownValue]);
  const meters = $derived(focus ? stepMeters(focus, steps) : null);
  const activeTier = $derived<Tier | null>(focus?.tier ?? null);

  const pct = (index: number) => (last ? (index / last) * 100 : 50);

  function stepLabel(step: ThinkingStep | undefined): string {
    if (!step) return "";
    const extra = step.effort ? effortLabel(step.effort) : step.level ? effortLabel(step.level) : "";
    return extra ? `${step.name} · ${extra}` : step.name;
  }
  const valueText = $derived(isRange ? `${stepLabel(steps[shownRange.lo])} → ${stepLabel(steps[shownRange.hi])}` : stepLabel(focus));

  function indexAt(clientX: number): number {
    const rect = track?.getBoundingClientRect();
    if (!rect?.width) return 0;
    return Math.round(Math.max(0, Math.min(1, (clientX - rect.left) / rect.width)) * last);
  }

  function commit(thumb: "one" | "lo" | "hi", index: number) {
    if (thumb === "one") {
      const next = Math.max(0, Math.min(last, index));
      if (next !== value) onchange?.(next);
      return;
    }
    if (!range) return;
    const next = thumb === "lo" ? clampRange(Math.min(index, range.hi), range.hi, steps.length) : clampRange(range.lo, Math.max(index, range.lo), steps.length);
    if (next.lo !== range.lo || next.hi !== range.hi) onrange?.(next.lo, next.hi);
  }

  function pointerDown(e: PointerEvent) {
    if (!steps.length || e.button !== 0) return;
    const index = indexAt(e.clientX);
    const thumb = range ? nearestThumb(index, range.lo, range.hi) : "one";
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    (e.currentTarget as HTMLElement).focus();
    drag = { thumb, index };
    if (live) commit(thumb, index);
    e.preventDefault();
  }
  function pointerMove(e: PointerEvent) {
    if (!drag) return;
    const index = indexAt(e.clientX);
    if (index === drag.index) return;
    drag = { thumb: drag.thumb, index };
    if (live) commit(drag.thumb, index);
  }
  function pointerUp(e: PointerEvent) {
    if (!drag) return;
    const { thumb } = drag;
    const index = indexAt(e.clientX);
    drag = null;
    commit(thumb, index);
  }

  /** The thumb the keys last moved in range mode: arrows move the upper limit, with Shift the lower one. */
  let keyThumb = $state<"lo" | "hi">("hi");
  function keyDown(e: KeyboardEvent) {
    const moves: Record<string, number> = { ArrowRight: 1, ArrowUp: 1, ArrowLeft: -1, ArrowDown: -1, PageUp: 5, PageDown: -5 };
    if (range) keyThumb = e.shiftKey ? "lo" : "hi";
    const thumb = range ? keyThumb : "one";
    const current = thumb === "one" ? Math.max(0, value) : thumb === "lo" ? range!.lo : range!.hi;
    let next: number;
    if (e.key === "Home") next = 0;
    else if (e.key === "End") next = last;
    else if (e.key in moves) next = current + moves[e.key];
    else return;
    e.preventDefault();
    e.stopPropagation();
    commit(thumb, next);
  }

  const tierNames: Record<Tier, () => string> = {
    light: () => tr("Snel", "Fast"),
    standard: () => tr("Gebalanceerd", "Balanced"),
    strong: () => tr("Zwaar", "Heavy"),
  };
  const speedLabels = () => [tr("Neemt de tijd", "Takes its time"), tr("Even geduld", "Bit of patience"), tr("Seconden", "Seconds"), tr("Snel", "Fast"), tr("Direct", "Instant")];
  const depthLabels = () => [tr("Basis", "Basic"), tr("Grondig", "Thorough"), tr("Diep", "Deep"), tr("Zeer diep", "Very deep"), tr("Maximaal", "Maximum")];
  const usageLabels = () => [tr("Gratis", "Free"), tr("Laag", "Low"), tr("Laag", "Low"), tr("Gemiddeld", "Medium"), tr("Hoog", "High"), tr("Zeer hoog", "Very high")];
  const meterRows = $derived(meters ? [
    { label: tr("Snelheid", "Speed"), value: meters.speed, text: speedLabels()[meters.speed - 1] },
    { label: tr("Diepgang", "Depth"), value: meters.depth, text: depthLabels()[meters.depth - 1] },
    { label: tr("Verbruik", "Usage"), value: meters.usage, text: usageLabels()[meters.usage] },
  ] : []);

  const tierActive = (tier: Tier) =>
    isRange ? (steps[shownRange.lo] && steps[shownRange.hi] ? TIERS.indexOf(tier) >= TIERS.indexOf(steps[shownRange.lo].tier) && TIERS.indexOf(tier) <= TIERS.indexOf(steps[shownRange.hi].tier) : false) : tier === activeTier;
</script>

<div class="thinking">
  <div class="head">
    <span class="bars" aria-hidden="true">
      {#each [4, 7, 10, 12] as h, i (h)}
        <span class:on={focus && i <= TIERS.indexOf(focus.tier) + 1} style:height="{h}px"></span>
      {/each}
    </span>
    <span class="title">{tr("Denkkracht", "Thinking power")}</span>
    <span class="pick">
      {#if isRange}
        {stepLabel(steps[shownRange.lo])} → {stepLabel(steps[shownRange.hi])}
      {:else if focus}
        <span class="name">{focus.name}</span>{#if focus.effort || focus.level}<span class="effort">{effortLabel(focus.effort ?? focus.level ?? "")}</span>{/if}
      {:else}
        <span class="hint">{tr("sleep om model en denkniveau te kiezen", "drag to select model & effort")}</span>
      {/if}
    </span>
  </div>

  <div
    class="track"
    class:dragging={!!drag}
    bind:this={track}
    role="slider"
    tabindex="0"
    aria-label={tr("Denkkracht", "Thinking power")}
    aria-valuemin={0}
    aria-valuemax={last}
    aria-valuenow={isRange ? (keyThumb === "lo" ? shownRange.lo : shownRange.hi) : Math.max(0, shownValue)}
    aria-valuetext={valueText}
    title={tr("sleep om model en denkniveau te kiezen", "drag to select model & effort")}
    onpointerdown={pointerDown}
    onpointermove={pointerMove}
    onpointerup={pointerUp}
    onpointercancel={() => (drag = null)}
    onkeydown={keyDown}
  >
    <span class="rail"></span>
    {#if isRange}
      <span class="fill" style:left="{pct(shownRange.lo)}%" style:width="{pct(shownRange.hi) - pct(shownRange.lo)}%"></span>
    {:else if shownValue >= 0}
      <span class="fill" style:left="0%" style:width="{pct(shownValue)}%"></span>
    {/if}
    {#each gaps as g (g)}
      <span class="gap" style:left="{(pct(g) + pct(g - 1)) / 2}%"></span>
    {/each}
    {#each steps as _, i (i)}
      <span class="tick" class:model={modelStartSet.has(i)} style:left="{pct(i)}%"></span>
    {/each}
    {#if isRange}
      <span class="thumb" style:left="{pct(shownRange.lo)}%"></span>
      <span class="thumb" style:left="{pct(shownRange.hi)}%"></span>
    {:else if shownValue >= 0}
      <span class="thumb" style:left="{pct(shownValue)}%"></span>
    {/if}
  </div>

  <div class="tiers">
    {#each ranges as r (r.from)}
      <button
        type="button"
        class="tier"
        class:on={tierActive(r.tier)}
        disabled={isRange}
        style:left="{pct((r.from + r.to) / 2)}%"
        onclick={() => commit("one", Math.floor((r.from + r.to) / 2))}
      >{tierNames[r.tier]()}</button>
    {/each}
  </div>

  {#if meterRows.length}
    <div class="meters">
      {#each meterRows as m (m.label)}
        <div class="meter">
          <span class="meter-label">{m.label}</span>
          <span class="segments" aria-hidden="true">
            {#each [1, 2, 3, 4, 5] as level (level)}
              <span class:on={level <= m.value}></span>
            {/each}
          </span>
          <span class="meter-text">{m.text}</span>
        </div>
      {/each}
    </div>
  {/if}
</div>

<style>
  .thinking { display: flex; flex-direction: column; padding: var(--space-4) var(--space-8) var(--space-8); border-bottom: 1px solid var(--line2); }
  .head { display: flex; align-items: center; gap: var(--space-6); min-width: 0; color: var(--paper); }
  .bars { display: inline-flex; align-items: flex-end; gap: var(--space-2); height: 12px; flex: none; }
  .bars span { width: 3px; background: var(--line2); }
  .bars span.on { background: var(--paper); }
  .title { font: var(--text-label); color: var(--text3); white-space: nowrap; }
  .pick { flex: 1; min-width: 0; display: flex; justify-content: flex-end; gap: var(--space-4); font: var(--text-detail); color: var(--text2); overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
  .pick .name { overflow: hidden; text-overflow: ellipsis; color: var(--paper); }
  .pick .effort { color: var(--text3); flex: none; }
  .pick .hint { color: var(--text3); overflow: hidden; text-overflow: ellipsis; }

  .track { position: relative; height: 26px; margin: var(--space-4) var(--space-6) 0; cursor: pointer; touch-action: none; user-select: none; outline: none; }
  .track:focus-visible .thumb { box-shadow: 0 0 0 3px color-mix(in srgb, var(--paper) 30%, transparent); }
  .rail, .fill { position: absolute; top: 11px; height: 4px; }
  .rail { left: 0; right: 0; background: var(--smoke); }
  .fill { background: var(--paper); transition: left var(--motion-standard), width var(--motion-standard); }
  .gap { position: absolute; top: 9px; width: 3px; height: 8px; transform: translateX(-50%); background: var(--menu); }
  .tick { position: absolute; top: 19px; width: 1px; height: 3px; transform: translateX(-50%); background: var(--line2); }
  .tick.model { height: 6px; background: var(--text3); }
  .thumb {
    position: absolute; top: 5px; width: 12px; height: 16px; transform: translateX(-50%); border: 1.5px solid var(--paper);
    border-radius: var(--radius-chip); background: var(--menu); box-shadow: var(--shadow-popover); transition: left var(--motion-standard);
  }
  .dragging .fill, .dragging .thumb { transition: none; }
  @media (prefers-reduced-motion: reduce) { .fill, .thumb { transition: none; } }

  .tiers { position: relative; height: 16px; margin: 0 var(--space-6); }
  .tier {
    position: absolute; top: 0; transform: translateX(-50%); margin: 0; padding: 0 var(--space-2); border: 0; background: transparent;
    font: var(--text-caption); color: var(--text3); white-space: nowrap;
  }
  .tier:hover:not(:disabled), .tier.on { color: var(--paper); background: transparent; }
  .tier:disabled { cursor: default; }

  .meters { display: grid; grid-template-columns: repeat(3, 1fr); margin-top: var(--space-6); border-top: 1px solid var(--line2); }
  .meter { display: flex; flex-direction: column; gap: var(--space-4); min-width: 0; padding: var(--space-6) var(--space-6) 0; }
  .meter + .meter { border-left: 1px solid var(--line2); }
  .meter-label { font: var(--text-caption); color: var(--text3); }
  .segments { display: flex; gap: var(--space-2); }
  .segments span { flex: 1; height: 3px; background: var(--smoke); }
  .segments span.on { background: var(--paper); }
  .meter-text { font: var(--text-detail); color: var(--paper); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
</style>
