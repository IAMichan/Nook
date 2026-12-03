<script lang="ts">
  // Above a chat's answer field while it starts with "@agent" (`ChatAgentHandoffPanel` on the Mac, CH-105): how far back
  // the chat goes along to the agent, how many messages that is, and what Return does (open the new-session composer,
  // where you pick the project and the agent). The same panel for every chat app, in the Chats tab and on a message card.
  import Ico from "../../components/ui/Ico.svelte";
  import {
    AGENT_ICON,
    AGENT_SCOPES,
    countText,
    formatSinceDate,
    scopeTitle,
    type AgentHandoffScope,
  } from "../../lib/chat-agent-handoff";
  import { tr } from "../../lib/i18n.svelte";

  let {
    scope = $bindable(),
    count,
    from = null,
    task = "",
    onopen,
  }: {
    scope: AgentHandoffScope;
    count: number;
    from?: Date | null;
    task: string;
    onopen: () => void;
  } = $props();

  const summary = $derived.by(() => {
    if (count === 0) {
      return tr(
        "Geen berichten in deze periode. De agent krijgt alleen je opdracht.",
        "No messages in this range. The agent gets only your task.",
      );
    }
    const messages = countText(count);
    const what = from
      ? tr("{messages} sinds {date}", "{messages} since {date}", { messages, date: formatSinceDate(from) })
      : messages;
    return tr(
      "{what} gaan mee als context. In de composer kies je het project en de agent.",
      "{what} go along as context. You choose the project and the agent in the composer.",
      { what },
    );
  });

  const openDisabled = $derived(count === 0 && !task.trim());
</script>

<div class="handoff" role="region" aria-label={tr("Agent starten met deze chat", "Start an agent with this chat")}>
  <div class="head">
    <span class="mark" aria-hidden="true"><Ico name={AGENT_ICON} size={12} stroke={2.4} /></span>
    <span class="title">{tr("Agent starten met deze chat", "Start an agent with this chat")}</span>
    <span class="spacer"></span>
    <button type="button" class="open-btn" disabled={openDisabled} onclick={onopen}>
      {tr("Open in composer", "Open in composer")}
    </button>
  </div>
  <span class="caption">{tr("Hoe ver terug", "How far back")}</span>
  <div class="chips" role="radiogroup" aria-label={tr("Hoe ver terug", "How far back")}>
    {#each AGENT_SCOPES as option (option)}
      <button
        type="button"
        role="radio"
        aria-checked={option === scope}
        class="chip"
        class:selected={option === scope}
        onclick={() => (scope = option)}
      >
        {scopeTitle(option)}
      </button>
    {/each}
  </div>
  <p class="summary" class:empty={count === 0}>{summary}</p>
</div>

<style>
  .handoff {
    display: flex;
    flex-direction: column;
    gap: var(--space-8);
    padding: var(--space-12) var(--space-16);
    background: var(--composer-tray);
    border: 1px solid var(--field-stroke);
    border-radius: var(--radius-sheet);
  }
  .head {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    min-width: 0;
  }
  .mark {
    width: 22px;
    height: 22px;
    flex: none;
    display: grid;
    place-items: center;
    border-radius: 50%;
    color: var(--iris);
    background: color-mix(in srgb, var(--iris) 14%, transparent);
  }
  .title {
    font: var(--text-emphasis);
    font-weight: 600;
    color: var(--paper);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .spacer {
    flex: 1;
    min-width: var(--space-8);
  }
  .open-btn {
    flex: none;
    height: 26px;
    padding: 0 var(--space-12);
    border: 0;
    border-radius: var(--radius-control);
    background: var(--iris);
    color: var(--on-iris);
    font: var(--text-label);
    font-weight: 600;
    white-space: nowrap;
    cursor: pointer;
    transition: background var(--motion-quick);
  }
  .open-btn:hover:not(:disabled) {
    background: color-mix(in srgb, var(--iris) 88%, var(--canvas));
  }
  .open-btn:disabled {
    opacity: 0.45;
    cursor: default;
  }
  .caption {
    font: var(--text-caption);
    color: var(--text3);
  }
  .chips {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .chip {
    height: 24px;
    padding: 0 var(--space-8);
    border: 1px solid var(--field-stroke);
    border-radius: var(--radius-chip);
    background: transparent;
    color: var(--text2);
    font: var(--text-caption);
    white-space: nowrap;
    cursor: pointer;
    transition: background var(--motion-hover), border-color var(--motion-hover), color var(--motion-hover);
  }
  .chip:hover {
    background: var(--row-hover);
    color: var(--paper);
  }
  .chip.selected {
    background: color-mix(in srgb, var(--iris) 18%, transparent);
    border-color: color-mix(in srgb, var(--iris) 48%, transparent);
    color: var(--paper);
    font-weight: 600;
  }
  .summary {
    margin: 0;
    font: var(--text-detail);
    color: var(--text2);
  }
  .summary.empty {
    color: var(--amber);
  }
</style>
