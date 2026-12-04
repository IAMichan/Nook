<script lang="ts">
  // Approval strip for untrusted commands from a repository's `nook.json` (`ProjectScriptApprovalStrip` on macOS,
  // AG-149): shown above the session's composer and in the panel corner when another session (or a settled session's
  // cleanup) waits for a yes. Skipping goes on without the untrusted scripts.
  import Ico from "../../../components/ui/Ico.svelte";
  import { tr } from "../../../lib/i18n.svelte";
  import { workspaceApi, type ProjectScriptRequest, type ScriptApprovalDecision } from "../../../lib/workspace/api";
  import { workspace } from "../../../lib/workspace/store.svelte";

  let {
    request,
    onview = null,
    compact = false,
  }: {
    request: ProjectScriptRequest;
    onview?: (() => void) | null;
    compact?: boolean;
  } = $props();

  let busy = $state(false);

  const projectLabel = $derived(request.project.split(/[\\/]/).filter(Boolean).pop() ?? request.project);
  const count = $derived(request.scripts.length);
  const title = $derived.by(() => {
    if (request.purpose === "settle") {
      return count === 1
        ? tr("{project} wil een opruimcommando uitvoeren", "{project} wants to run a cleanup command", { project: projectLabel })
        : tr("{project} wil {count} opruimcommando's uitvoeren", "{project} wants to run {count} cleanup commands", { project: projectLabel, count });
    }
    return count === 1
      ? tr("{project} wil een setup-commando uitvoeren", "{project} wants to run a setup command", { project: projectLabel })
      : tr("{project} wil {count} setup-commando's uitvoeren", "{project} wants to run {count} setup commands", { project: projectLabel, count });
  });

  async function decide(decision: ScriptApprovalDecision) {
    if (busy) return;
    busy = true;
    try {
      await workspaceApi.decideScriptApproval(request.id, decision);
      await workspace.refresh();
    } finally {
      busy = false;
    }
  }
</script>

<div class="strip" class:compact role="region" aria-label={title}>
  <div class="head">
    <span class="mark" aria-hidden="true"><Ico name="shield" size={15} /></span>
    <div class="text">
      <div class="title">{title}</div>
      <div class="detail">
        {tr(
          "Uit de nook.json van het project. Voer alleen commando's uit die je vertrouwt.",
          "From the project's nook.json. Run only commands you trust.",
        )}
      </div>
    </div>
  </div>

  <div class="commands">
    {#each request.scripts as script (script.id + ":" + script.command)}
      <div class="cmd-row">
        {#if script.name && script.name !== script.command}
          <span class="cmd-name">{script.name}</span>
        {/if}
        <code class="cmd-code">{script.command}</code>
      </div>
    {/each}
  </div>

  <div class="actions">
    <button type="button" class="primary" disabled={busy} onclick={() => decide("run")}>
      {tr("Uitvoeren", "Run")}
    </button>
    <button type="button" class="ghost" disabled={busy} onclick={() => decide("skip")}>
      {tr("Overslaan", "Skip")}
    </button>
    <button type="button" class="ghost" disabled={busy} onclick={() => decide("always")}>
      {tr("Altijd toestaan voor dit project", "Always allow for this project")}
    </button>
    {#if onview}
      <span class="spacer"></span>
      <button type="button" class="ghost" disabled={busy} onclick={onview}>
        {tr("Bekijk", "View")}
      </button>
    {/if}
  </div>
</div>

<style>
  .strip {
    display: flex;
    flex-direction: column;
    gap: var(--space-8);
    padding: var(--space-12);
    border-radius: var(--radius-composer);
    border: 1px solid color-mix(in srgb, var(--amber) 38%, var(--line2));
    background: var(--surface);
  }
  .strip.compact {
    border-radius: var(--radius-card);
    background: var(--menu);
    box-shadow: var(--shadow-popover);
  }
  .head {
    display: flex;
    align-items: flex-start;
    gap: var(--space-8);
  }
  .mark {
    display: inline-flex;
    color: var(--amber);
    flex: none;
    margin-top: var(--space-2);
  }
  .text {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    min-width: 0;
    flex: 1;
  }
  .title {
    font: var(--text-emphasis);
    color: var(--paper);
  }
  .detail {
    font: var(--text-detail);
    color: var(--text2);
  }
  .commands {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding: var(--space-8);
    border-radius: var(--radius-control);
    border: 1px solid var(--line);
    background: var(--bg);
    max-height: 150px;
    overflow-y: auto;
  }
  .cmd-row {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    min-width: 0;
  }
  .cmd-name {
    font: var(--text-detail);
    color: var(--text2);
  }
  .cmd-code {
    font: var(--text-detail);
    font-family: var(--mono);
    color: var(--paper);
    white-space: pre-wrap;
    word-break: break-word;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-6);
  }
  .spacer {
    flex: 1;
  }
</style>
