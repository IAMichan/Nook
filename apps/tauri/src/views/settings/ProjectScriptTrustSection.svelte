<script lang="ts">
  // Settings › Projects › Allowed nook.json commands (`ProjectScriptTrustSection` on macOS, AG-149):
  // lists every exact command allowed to run automatically for this repository (all worktrees share one key) and
  // revokes individual commands or all of them.
  import { locale, tr } from "../../lib/i18n.svelte";
  import { workspaceApi, type TrustedProjectCommand } from "../../lib/workspace/api";

  let { folder }: { folder: string } = $props();

  let projectKey = $state("");
  let entries = $state<TrustedProjectCommand[]>([]);
  let error = $state<string | null>(null);
  let busy = $state(false);

  async function load(target: string) {
    if (!target) {
      projectKey = "";
      entries = [];
      return;
    }
    error = null;
    try {
      const view = await workspaceApi.scriptTrustList(target);
      projectKey = view.projectKey;
      entries = view.entries;
    } catch (e) {
      error = String(e);
    }
  }

  $effect(() => {
    void load(folder);
  });

  function formatDate(iso: string): string {
    const ms = Date.parse(iso);
    if (!Number.isFinite(ms)) return iso;
    return new Date(ms).toLocaleDateString(locale(), { dateStyle: "medium" });
  }

  async function revoke(command: string) {
    if (!projectKey || busy) return;
    busy = true;
    error = null;
    try {
      await workspaceApi.scriptTrustRevoke(projectKey, command);
      await load(folder);
    } catch (e) {
      error = String(e);
    } finally {
      busy = false;
    }
  }

  async function revokeAll() {
    if (!projectKey || busy) return;
    busy = true;
    error = null;
    try {
      await workspaceApi.scriptTrustRevokeAll(projectKey);
      await load(folder);
    } catch (e) {
      error = String(e);
    } finally {
      busy = false;
    }
  }
</script>

<h3>{tr("Toegestane nook.json-commando's", "Allowed nook.json commands")}</h3>
<p class="section-info">
  {tr(
    "Commando's uit de nook.json van dit project die vanzelf draaien (setup van een nieuwe worktree, opruimen na afronden). Elk ander commando, of een dat veranderd is, vraagt eerst. Commando's die je zelf toevoegt zijn toegestaan.",
    "Commands from this project's nook.json that run by themselves (setup of a new worktree, cleanup after settling). Any other command, or one that changed, asks first. Commands you add yourself are allowed.",
  )}
</p>
<div class="group">
  {#if entries.length === 0}
    <p class="note">{tr("Nog geen commando's toegestaan", "No commands allowed yet")}</p>
  {:else}
    {#each entries as entry (entry.command)}
      <div class="row cmd-item">
        <div class="cmd-meta">
          <code class="cmd-text">{entry.command}</code>
          <span class="cmd-date">
            {tr("Toegestaan {date}", "Allowed {date}", { date: formatDate(entry.approvedAt) })}
          </span>
        </div>
        <button type="button" class="small" disabled={busy} onclick={() => revoke(entry.command)}>
          {tr("Intrekken", "Revoke")}
        </button>
      </div>
    {/each}
    {#if entries.length > 1}
      <div class="row">
        <span>{tr("Alle toegestane commando's", "All allowed commands")}</span>
        <button type="button" class="small" disabled={busy} onclick={revokeAll}>
          {tr("Alles intrekken", "Revoke all")}
        </button>
      </div>
    {/if}
  {/if}
</div>
{#if error}<p class="note err">{error}</p>{/if}

<style>
  .cmd-item {
    align-items: flex-start;
    gap: var(--space-12);
  }
  .cmd-meta {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    min-width: 0;
    flex: 1;
  }
  .cmd-text {
    font: var(--text-detail);
    font-family: var(--mono);
    color: var(--paper);
    white-space: pre-wrap;
    word-break: break-word;
  }
  .cmd-date {
    font: var(--text-detail);
    color: var(--text3);
  }
</style>
