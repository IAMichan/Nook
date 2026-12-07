<script lang="ts" module>
  /** One button a row slides open: its words, icon and color, and what it does. */
  export type RowSwipe = { label: string; icon: string; tone: string; run: () => void };
</script>

<script lang="ts">
  // One session on a shelf (`AgentRow`), the Mac's sidebar row (`AgentRowLayout`): the folder with the state or age on
  // the right; the title; and the branch with what it changed ("+120 −8") and the agent's logo at its end. Without a
  // branch or changes the logo moves up beside the title and the row keeps two lines. Touch and hold for what you can do with it. With `left` and `right` it swipes as the iPhone's
  // row (`SessionSwipes`) and the Chats list: to the right one action (read or unread), to the left its buttons, the
  // outermost of which a full swipe runs when `full` allows it. With `onsettle` a finished row shows its Settle check at
  // its end, the Mac's checkmark under the pointer (`SettleCheck` on the iPhone).
  import { age, needsYouState, type SessionDigest } from "../../../lib/companion";
  import { SWIPE_BUTTON, swipeAxis, swipeOffset, swipeRelease } from "../../../lib/companion-nav";
  import { haptic } from "../../../lib/haptics";
  import AgentMark from "./AgentMark.svelte";
  import StatusPill from "../../../components/ui/StatusPill.svelte";
  import MiddleText from "./MiddleText.svelte";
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
  /** Only what needs you, and what is done since you last looked, is set in full strength, as on the Mac. */
  const receded = $derived(!needs && !done);
  const branch = $derived(session.branch && session.branch !== session.folder ? session.branch : "");
  const added = $derived(session.linesAdded ?? 0);
  const removed = $derived(session.linesRemoved ?? 0);
  const changes = $derived(added + removed > 0);
  const meta = $derived(!!branch || changes);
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
      <span class="body">
        <span class="l1">
          <Ico name="folder" size={11} stroke={2} /><span class="folder">{session.folder}</span>
          <span class="slot">{#if pill}<StatusPill attention={session.items[0]?.kind === "approval" ? "approval" : session.items[0]?.kind === "question" ? "input" : session.attention} />{:else}<span class="age">{age(session.updated)}</span>{/if}</span>
        </span>
        <span class="l2">
          {#if session.pinned}<span class="pin" aria-label="Pinned"><Ico name="pin" size={10} stroke={2} /></span>{/if}
          <strong class:receded>{session.title}</strong>
          {#if !meta}<span class="logo"><AgentMark agent={session.agent} size={14} quiet={receded && session.attention !== "working"} /></span>{/if}
        </span>
        {#if meta}
          <span class="l3">
            {#if branch}<span class="branch"><MiddleText text={branch} /></span>{/if}
            <span class="fill"></span>
            {#if changes}<span class="changes"><span class="add">+{added}</span><span class="rem">−{removed}</span></span>{/if}
            <span class="logo"><AgentMark agent={session.agent} size={14} quiet={receded && session.attention !== "working"} /></span>
          </span>
        {/if}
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
  .row { width: 100%; display: flex; align-items: flex-start; padding: 12px 10px; text-align: left; box-sizing: border-box; -webkit-touch-callout: none; user-select: none; }
  .row.swipes { touch-action: pan-y; }
  .body { flex: 1; min-width: 0; display: flex; flex-direction: column; }
  .l1, .l2, .l3 { display: flex; align-items: center; gap: 6px; min-width: 0; }
  .l1 { font: var(--pt-detail); color: var(--text3); min-height: 20px; }
  .l2 { margin-top: 6px; min-height: 20px; gap: 8px; }
  .l3 { margin-top: 2px; font: var(--pt-detail); color: var(--text3); min-height: 16px; gap: 8px; }
  .folder { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; min-width: 0; flex: 1; }
  .slot { flex: none; margin-left: 8px; }
  .age { font: var(--pt-detail); color: var(--text3); }
  .pin { color: var(--text3); display: inline-flex; flex: none; }
  strong { flex: 1; min-width: 0; font: var(--pt-strong); color: var(--paper); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  strong.receded { font: var(--pt-body); color: var(--text2); }
  .branch { min-width: 0; display: inline-flex; }
  .fill { flex: 1; }
  .changes { flex: none; display: inline-flex; gap: 4px; font-family: var(--mono); font-size: 0.85em; }
  .add { color: var(--added); }
  .rem { color: var(--removed); }
  .logo { flex: none; display: inline-flex; padding-right: 3px; }
</style>
