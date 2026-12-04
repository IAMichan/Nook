<script lang="ts" module>
  /** One button a row slides open: its words, icon and color, and what it does. */
  export type RowSwipe = { label: string; icon: string; tone: string; run: () => void };
</script>

<script lang="ts">
  // One session on a shelf (`AgentRow`): the agent's logo, the title with its state or age in the corner, and the folder
  // and branch under it. Touch and hold for what you can do with it. With `left` and `right` it swipes as the iPhone's
  // row (`SessionSwipes`) and the Chats list: to the right one action (read or unread), to the left its buttons, the
  // outermost of which a full swipe runs when `full` allows it. With `onsettle` a finished row shows its Settle check at
  // its end, the Mac's checkmark under the pointer (`SettleCheck` on the iPhone).
  import { age, needsYouState, type SessionDigest } from "../../../lib/companion";
  import { SWIPE_BUTTON, swipeAxis, swipeOffset, swipeRelease } from "../../../lib/companion-nav";
  import { haptic } from "../../../lib/haptics";
  import AgentMark from "./AgentMark.svelte";
  import StatusPill from "../../../components/ui/StatusPill.svelte";
  import Ico from "../../../components/ui/Ico.svelte";
  let { session, onopen, onhold, left = [], right = null, full = false, onsettle, settleLabel = "Settle" }: {
    session: SessionDigest;
    onopen: () => void;
    onhold?: (r: DOMRect) => void;
    /** The buttons to the left, outermost first. */
    left?: RowSwipe[];
    right?: RowSwipe | null;
    /** A full swipe to the left runs the outermost button. */
    full?: boolean;
    /** Settles the session from the check at the row's end. */
    onsettle?: () => void;
    settleLabel?: string;
  } = $props();
  const needs = $derived(session.items.length > 0 || needsYouState(session.attention));
  const done = $derived(session.attention === "ready");
  const pill = $derived(needs || session.attention === "working" || done);
  let press: ReturnType<typeof setTimeout> | undefined;
  let held = false;
  let el = $state<HTMLButtonElement | null>(null);

  // Swiping, as the Chats list: a sideways drag moves the row, one up or down leaves it to the list's scroll.
  let drag = $state<{ x0: number; y0: number; dx: number; axis: "pending" | "horizontal" | "vertical" } | null>(null);
  let opened = $state(false);
  /** The tap that ends a swipe does not open the session. */
  let swiped = false;
  const buttons = $derived(left.slice().reverse());
  const swipes = $derived(left.length > 0 || !!right);
  const offset = $derived(drag?.axis === "horizontal"
    ? swipeOffset(drag.dx, { right: !!right, buttons: left.length, open: opened, full })
    : opened ? -left.length * SWIPE_BUTTON : 0);

  function down(e: PointerEvent) {
    held = false;
    swiped = false;
    if (swipes) drag = { x0: e.clientX, y0: e.clientY, dx: 0, axis: "pending" };
    if (!onhold) return;
    press = setTimeout(() => { held = true; drag = null; if (el) onhold?.(el.getBoundingClientRect()); }, 450);
  }
  const up = () => clearTimeout(press);
  function move(e: PointerEvent) {
    if (!drag) { if (Math.abs(e.movementY) > 2) up(); return; }
    const dx = e.clientX - drag.x0;
    const dy = e.clientY - drag.y0;
    if (drag.axis === "pending") {
      drag.axis = swipeAxis(dx, dy);
      if (drag.axis === "pending") return;
      up();
      if (drag.axis === "vertical") return void (drag = null);
      (e.currentTarget as HTMLElement).setPointerCapture?.(e.pointerId);
    }
    drag.dx = dx;
  }
  function release() {
    up();
    const d = drag;
    drag = null;
    if (!d || d.axis !== "horizontal") return;
    swiped = true;
    const outcome = swipeRelease(swipeOffset(d.dx, { right: !!right, buttons: left.length, open: opened, full }),
                                 { right: !!right, buttons: left.length, full });
    opened = outcome === "open";
    if (outcome === "right" && right) { haptic(); right.run(); }
    if (outcome === "left" && left[0]) { haptic(); left[0].run(); }
  }
  function tap() {
    if (held || swiped) return void (swiped = false);
    if (opened) return void (opened = false);
    onopen();
  }
</script>

<div class="swipe">
  {#if offset > 0 && right}
    <div class="under start tone-{right.tone}" class:armed={offset >= 80}><Ico name={right.icon} size={20} /><span>{right.label}</span></div>
  {:else if offset < 0}
    <div class="under end" style:width="{left.length * SWIPE_BUTTON}px">
      {#each buttons as a (a.label)}
        <button class="action tone-{a.tone}" tabindex={opened ? 0 : -1} onclick={() => { opened = false; haptic(); a.run(); }}><Ico name={a.icon} size={18} /><span>{a.label}</span></button>
      {/each}
    </div>
  {/if}
  <div class="slide" class:dragging={drag?.axis === "horizontal"} style:transform={offset ? `translateX(${offset}px)` : undefined}>
    <button bind:this={el} class="row row-press" class:swipes onclick={tap} onpointerdown={down} onpointermove={move} onpointerup={release} onpointerleave={() => drag?.axis !== "horizontal" && up()} onpointercancel={() => { up(); drag = null; }} oncontextmenu={(e) => e.preventDefault()}>
      <span class="logo"><AgentMark agent={session.agent} size={20} quiet={!needs && session.attention !== "working" && !done} /></span>
      <span class="body">
        <span class="l1">
          <strong class:needs={needs || done}>{session.title}</strong>
          {#if pill}<StatusPill attention={session.items[0]?.kind === "approval" ? "approval" : session.items[0]?.kind === "question" ? "input" : session.attention} />{:else}<span class="age">{age(session.updated)}</span>{/if}
        </span>
        <span class="meta">
          <Ico name="folder" size={11} stroke={2} /><span class="folder">{session.folder}</span>
          {#if session.branch && session.branch !== session.folder}<span>·</span><code>{session.branch}</code>{/if}
        </span>
      </span>
    </button>
    {#if onsettle}
      <button class="settle press" aria-label={settleLabel} onclick={() => { haptic(); onsettle?.(); }}><span class="ring"><Ico name="check" size={14} stroke={2.4} /></span></button>
    {/if}
  </div>
</div>

<style>
  .swipe { position: relative; overflow: hidden; margin: 0 8px; }
  .slide { position: relative; background: var(--canvas); transition: transform 220ms cubic-bezier(0.2, 0.9, 0.25, 1); }
  .slide.dragging { transition: none; }
  .slide:has(.settle) { display: flex; align-items: center; }
  .slide:has(.settle) .row { flex: 1; min-width: 0; }
  .settle { flex: none; width: 44px; height: 44px; display: inline-flex; align-items: center; justify-content: center; color: var(--text2) !important; }
  .ring { width: 28px; height: 28px; border-radius: 50%; border: 1px solid var(--hairline); display: inline-flex; align-items: center; justify-content: center; }
  .under { position: absolute; top: 0; bottom: 0; display: flex; align-items: center; font: var(--pt-label); }
  .under.start { left: 0; right: 0; gap: 8px; padding-left: 20px; opacity: 0.7; transition: opacity 150ms; }
  .under.start.armed { opacity: 1; }
  .under.end { right: 0; }
  .action { flex: 1; height: 100%; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 4px; font: var(--pt-caption) !important; }
  .tone-blue { background: var(--blue) !important; color: var(--ink) !important; }
  .tone-amber { background: var(--amber) !important; color: var(--ink) !important; }
  .tone-mint { background: var(--mint) !important; color: var(--ink) !important; }
  .tone-coral { background: var(--coral) !important; color: var(--ink) !important; }
  .tone-smoke { background: var(--smoke) !important; color: var(--paper) !important; }
  .row { width: 100%; display: flex; align-items: flex-start; gap: 10px; padding: 12px 10px; text-align: left; box-sizing: border-box; -webkit-touch-callout: none; user-select: none; }
  .row.swipes { touch-action: pan-y; }
  .logo { width: 22px; height: 22px; display: inline-flex; align-items: center; justify-content: center; padding-top: 1px; flex: none; }
  .body { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 4px; }
  .l1 { display: flex; align-items: baseline; gap: 8px; }
  strong { flex: 1; min-width: 0; font: var(--pt-strong); color: var(--text-strong); display: -webkit-box; -webkit-line-clamp: 2; line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
  strong.needs { color: var(--paper); }
  .age { font: var(--pt-detail); color: var(--text3); flex: none; }
  .meta { display: flex; align-items: center; gap: 6px; font: var(--pt-detail); color: var(--text3); min-width: 0; }
  .folder { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; flex: none; max-width: 50%; }
  code { font: var(--pt-code); font-size: 13px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; min-width: 0; color: var(--text3); }
</style>
