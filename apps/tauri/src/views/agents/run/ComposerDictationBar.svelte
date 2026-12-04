<script lang="ts">
  // Above the session composer text while dictating (`ComposerDictationBar` on the Mac, AG-91):
  // live status, 12 voice-level bars, and Discard (Esc) / Finish buttons.
  import Ico from "../../../components/ui/Ico.svelte";
  import { tr } from "../../../lib/i18n.svelte";
  import { barLevels, type DictationPhase } from "../../../lib/workspace/composer-dictation";

  let {
    phase,
    sendsWhenDone = false,
    level = 0,
    ondiscard,
    onfinish,
  }: {
    phase: DictationPhase;
    sendsWhenDone?: boolean;
    level?: number;
    ondiscard: () => void;
    onfinish: () => void;
  } = $props();

  const status = $derived(
    sendsWhenDone
      ? tr("Wordt verstuurd zodra je woorden er zijn", "Sends as soon as your words are in")
      : phase === "listening"
        ? tr("Luistert… je tekst komt in het concept", "Listening… your words go into the draft")
        : tr("Je woorden komen eraan…", "Your words are on their way…"),
  );

  const bars = $derived(barLevels(phase === "listening" ? level : 0));
</script>

{#if phase !== "idle"}
  <div class="dictation-bar" role="status" aria-live="polite" aria-label={status}>
    <span class="dot" class:pulsing={phase === "listening"} aria-hidden="true"></span>
    <span class="status">{status}</span>
    <span class="bars" aria-hidden="true">
      {#each bars as height, i (i)}
        <span class="bar-line" style={`height: ${Math.round(height * 12)}px`}></span>
      {/each}
    </span>
    <span class="spacer"></span>
    <button
      type="button"
      class="act"
      title={tr("Opname weggooien (Esc)", "Discard the recording (Esc)")}
      aria-label={tr("Opname weggooien (Esc)", "Discard the recording (Esc)")}
      onclick={ondiscard}>
      <Ico name="x" size={13} stroke={2.4} />
    </button>
    {#if phase === "listening"}
      <button
        type="button"
        class="act finish"
        title={tr("Klaar met inspreken", "Finish dictating")}
        aria-label={tr("Klaar met inspreken", "Finish dictating")}
        onclick={onfinish}>
        <Ico name="check" size={13} stroke={2.4} />
      </button>
    {/if}
  </div>
{/if}

<style>
  .dictation-bar {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    padding-bottom: var(--space-2);
  }
  .dot {
    width: 7px;
    height: 7px;
    border-radius: 999px;
    background: var(--coral);
    flex: none;
  }
  .dot.pulsing {
    animation: dict-pulse 1.2s ease-in-out infinite;
  }
  @keyframes dict-pulse {
    0%, 100% { opacity: 1; }
    50% { opacity: 0.4; }
  }
  .status {
    font: var(--text-detail);
    color: var(--text2);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .bars {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    height: 12px;
    flex: none;
  }
  .bar-line {
    width: 2px;
    min-height: 2px;
    border-radius: 999px;
    background: var(--iris);
    transition: height 80ms linear;
  }
  .spacer {
    flex: 1;
    min-width: var(--space-4);
  }
  .act {
    display: grid;
    place-items: center;
    width: 22px;
    height: 22px;
    margin: 0;
    padding: 0;
    border: 0;
    border-radius: var(--radius-control);
    background: transparent;
    color: var(--text2);
    flex: none;
  }
  .act:hover {
    background: var(--smoke);
    color: var(--paper);
  }
  .act.finish {
    color: var(--iris);
  }
</style>
