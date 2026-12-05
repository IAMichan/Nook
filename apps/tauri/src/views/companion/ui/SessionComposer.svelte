<script lang="ts">
  // The composer of every conversation (`SessionComposer`). With the turn's choices (`controls`: model, mode, steer,
  // sources) it is laid out as the Mac's: the text across the whole box on top, and under it one row with the "+" for
  // pictures and a file (`leading`, `PhotoButton`), the choices (scrolling sideways and fading out when they do not fit,
  // instead of cutting their words), and the microphone and the round send button at its end (Stop while work runs and
  // nothing is typed). Without choices (a chat) it is one line as the phone's own messaging apps are: the "+", the text
  // beside it, and the buttons at its end. The field is a finger high, grows with what you write up to `maxLines` and
  // scrolls after that; the buttons stay at its bottom.
  import type { Snippet } from "svelte";
  import { tr } from "../../../lib/i18n.svelte";
  import Ico from "../../../components/ui/Ico.svelte";
  import DictationButton from "./DictationButton.svelte";

  let {
    value = $bindable(""), placeholder, onsend, onstop, canSend = true, sending = false, minHeight = 0, maxLines = 6, controls, leading, autofocus = false, attached = false,
  }: {
    value: string;
    placeholder: string;
    onsend: (text: string) => void;
    /** Shown instead of Send while nothing is typed. */
    onstop?: () => void;
    canSend?: boolean;
    sending?: boolean;
    /** Room for the text before you type: a few lines when starting a session; at least a finger high. */
    minHeight?: number;
    /** How many lines the field grows to before it scrolls. */
    maxLines?: number;
    controls?: Snippet;
    /** The "+" at the start of the line (`PhotoButton`); left out where nothing but words can go. */
    leading?: Snippet;
    autofocus?: boolean;
    /** A picture or file waits to go: Send works without words. */
    attached?: boolean;
  } = $props();
  let field = $state<HTMLTextAreaElement | null>(null);
  let focused = $state(false);
  const typed = $derived(value.trim().length > 0 || attached);
  /** A finger's width: the line's buttons and the line itself are never smaller. */
  const TARGET = 44;
  $effect(() => { if (autofocus) field?.focus(); });

  function send() {
    if (!typed || !canSend || sending) return;
    onsend(value.trim());
  }
</script>

<!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions -->
<div class="box" class:focused class:stacked={!!controls} onclick={() => field?.focus()}>
  {#if controls}
    <textarea bind:this={field} bind:value {placeholder} rows="1" class="alone"
      style:min-height="{Math.max(TARGET, minHeight - TARGET)}px" style:max-height="calc({maxLines}lh + 24px)"
      onfocus={() => (focused = true)} onblur={() => (focused = false)}></textarea>
    <div class="line">
      {#if leading}<span class="lead">{@render leading()}</span>{/if}
      <div class="controls" class:alone={!leading}>{@render controls()}</div>
      {@render ends()}
    </div>
  {:else}
    <div class="line">
      {#if leading}<span class="lead">{@render leading()}</span>{/if}
      <textarea bind:this={field} bind:value {placeholder} rows="1" class:alone={!leading}
        style:min-height="{Math.max(TARGET, minHeight)}px" style:max-height="calc({maxLines}lh + 24px)"
        onfocus={() => (focused = true)} onblur={() => (focused = false)}></textarea>
      {@render ends()}
    </div>
  {/if}
</div>

{#snippet ends()}
  <DictationButton bind:value />
  {#if onstop && !typed}
    <button class="send" aria-label={tr("Stop", "Stop")} onclick={(e) => { e.stopPropagation(); onstop?.(); }}><span class="disc on"><span class="stopsq"></span></span></button>
  {:else}
    <button class="send" disabled={!typed || !canSend || sending} aria-label={tr("Verstuur", "Send")} onclick={(e) => { e.stopPropagation(); send(); }}>
      <span class="disc" class:on={typed && canSend}>{#if sending}<span class="spin"></span>{:else}<Ico name="arrow-up" size={15} stroke={3} />{/if}</span>
    </button>
  {/if}
{/snippet}

<style>
  .box { position: relative; background: var(--surface); border-radius: 16px; border: 1px solid var(--field-stroke); padding: 4px; transition: border-color var(--reveal); }
  .box::before { content: ""; position: absolute; inset: -1px; border-radius: 16px; padding: 1px; background: linear-gradient(rgba(255, 255, 255, 0.06), transparent 50%); -webkit-mask: linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0); -webkit-mask-composite: xor; mask: linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0); mask-composite: exclude; pointer-events: none; }
  .box.focused { border-color: color-mix(in srgb, var(--iris) 35%, transparent); }
  .line { display: flex; align-items: flex-end; }
  .lead { display: inline-flex; flex: none; }
  /* One line sits in the middle of the line's buttons (12 px above and below a 20 px line); room for more (a new
     session) starts at the top. */
  textarea { flex: 1; min-width: 0; box-sizing: border-box; resize: none; field-sizing: content; padding: 12px 4px 12px 0; line-height: 1.4; overflow-y: auto; caret-color: var(--iris); }
  textarea.alone { padding-left: 12px; }
  .stacked textarea { width: 100%; padding-right: 12px; }
  .stacked .line { align-items: center; }
  /* The choices fade out under the buttons instead of ending in a hard cut. */
  .controls { flex: 1; min-width: 0; display: flex; align-items: center; gap: 4px; padding: 0 4px 0 0; overflow-x: auto; scrollbar-width: none; overscroll-behavior-x: contain;
    -webkit-mask-image: linear-gradient(to right, black 90%, transparent); mask-image: linear-gradient(to right, black 90%, transparent); }
  .controls.alone { padding-left: 4px; }
  .controls::-webkit-scrollbar { display: none; }
  .controls > :global(*) { flex: none; }
  .send { width: 44px; height: 44px; flex: none; display: inline-flex; align-items: center; justify-content: center; padding: 0 !important; background: transparent !important; }
  .send:disabled { opacity: 1 !important; }
  .disc { width: 34px; height: 34px; border-radius: 50%; display: inline-flex; align-items: center; justify-content: center; background: var(--smoke); color: var(--text3); transition: background-color var(--reveal), color var(--reveal); }
  .disc.on { background: var(--iris); color: var(--on-iris); }
  .stopsq { width: 11px; height: 11px; border-radius: 2px; background: var(--on-iris); }
  .spin { width: 14px; height: 14px; border-radius: 50%; border: 2px solid var(--text3); border-top-color: transparent; animation: spin 0.8s linear infinite; }
  @keyframes spin { to { transform: rotate(360deg); } }
</style>
