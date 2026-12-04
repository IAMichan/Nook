<script lang="ts">
  // Full proactive proposal card in the bar (UI-46): shown when the user clicks "View" or the proposal sentence
  // ("Shall I add this to your calendar?"), letting them approve, decline, mute this app, or keep it for later.
  import type { Nudge } from "../../lib/services";
  import type { NudgeAnswer } from "../../lib/nudge-bar.svelte";
  import { tr } from "../../lib/i18n.svelte";
  import NoticeOk from "../NoticeOk.svelte";
  import Ico from "../ui/Ico.svelte";
  import BarCard from "./BarCard.svelte";

  let {
    nudge,
    height = $bindable(0),
    onanswer,
  }: {
    nudge: Nudge;
    height?: number;
    onanswer: (kind: NudgeAnswer) => void;
  } = $props();

  const steps = $derived(
    nudge.steps.length > 0 ? nudge.steps : nudge.actions.map((a) => a.tool.replaceAll("_", " ")),
  );
  const body = $derived((nudge.body || "").trim());
  const showBody = $derived(!!body && body !== nudge.line.trim());
</script>

<BarCard mood="seen" tint="var(--iris)" label={nudge.line} bind:height>
  <div class="head">
    <span class="spark"><Ico name="sparkles" size={14} /></span>
    <span class="context">{tr("Ik dacht mee · {app}", "A thought · {app}", { app: nudge.app })}</span>
  </div>
  <div class="title">{nudge.line}</div>
  {#if showBody}
    <div class="body">{body}</div>
  {:else if !steps.length}
    <div class="body">{tr("Zal ik dit voor je doen?", "Shall I do this for you?")}</div>
  {/if}
  {#if steps.length}
    <ul class="steps">
      {#each steps as step, i (i)}
        <li>{step}</li>
      {/each}
    </ul>
  {/if}
  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <div class="buttons" onmousedown={(e) => e.stopPropagation()}>
    <button type="button" class="action primary" onclick={() => onanswer(nudge.actions.length ? "yes" : "open")}>
      <Ico name="check" size={14} />
      <span>{nudge.actions.length ? tr("Doe maar", "Go ahead") : tr("Handig", "Handy")}</span>
    </button>
    <button type="button" class="action" onclick={() => onanswer("no")}>
      {tr("Nee", "No")}
    </button>
    <button type="button" class="action subtle" onclick={() => onanswer("mute")}>
      {tr("Niet in deze app", "Not in this app")}
    </button>
    <NoticeOk square onclick={() => onanswer("later")} />
  </div>
</BarCard>

<style>
  .head {
    display: flex;
    align-items: center;
    gap: var(--space-6);
    min-height: 20px;
    min-width: 0;
  }
  .spark {
    display: inline-flex;
    color: var(--iris);
    flex: none;
  }
  .context {
    font: var(--text-label);
    color: var(--text2);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    min-width: 0;
  }
  .title {
    font: var(--text-heading);
    color: var(--paper);
    line-height: 1.3;
  }
  .body {
    font: var(--text-body);
    color: var(--text2);
    line-height: 1.45;
    display: -webkit-box;
    -webkit-line-clamp: 4;
    line-clamp: 4;
    -webkit-box-orient: vertical;
    overflow: hidden;
  }
  .steps {
    margin: 0;
    padding-left: var(--space-18);
    color: var(--text2);
    font: var(--text-body);
    line-height: 1.45;
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
  }
  .buttons {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    margin-top: var(--space-12);
    flex-wrap: wrap;
  }
  .action {
    display: inline-flex;
    align-items: center;
    gap: var(--space-6);
    height: 36px;
    padding: 0 var(--space-14);
    border-radius: var(--radius-card);
    border: 1px solid var(--line2);
    background: var(--graphite);
    color: var(--paper);
    font: var(--text-emphasis);
    font-weight: 600;
    white-space: nowrap;
    cursor: pointer;
    transition: background var(--motion-quick);
  }
  .action:hover {
    background: var(--smoke);
  }
  .action.primary {
    background: var(--iris);
    border-color: transparent;
    color: var(--paper);
  }
  .action.primary:hover {
    filter: brightness(1.08);
  }
  .action.subtle {
    background: transparent;
    border-color: transparent;
    color: var(--text2);
    font-weight: 500;
  }
  .action.subtle:hover {
    background: var(--graphite);
    color: var(--paper);
  }
</style>
