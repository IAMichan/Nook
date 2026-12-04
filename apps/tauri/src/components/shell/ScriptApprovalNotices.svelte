<script lang="ts">
  // Corner overlay for pending `nook.json` script approval requests whose session is not currently shown on screen
  // (matching macOS `PanelView` corner bar for `ProjectScriptApprovals`, AG-149).
  import { agents } from "../../lib/agents.svelte";
  import { nook } from "../../lib/state.svelte";
  import { workspace } from "../../lib/workspace/store.svelte";
  import ProjectScriptApprovalStrip from "../../views/agents/run/ProjectScriptApprovalStrip.svelte";

  let {
    activeRoute,
    onopen,
  }: {
    activeRoute: string;
    onopen: (sessionKey: string) => void;
  } = $props();

  $effect(() => {
    if (nook.info?.capabilities.localAgents !== false) {
      workspace.start();
    }
  });

  // Hide requests whose own RunPanel is currently visible on screen (that RunPanel renders the strip above its composer).
  const cornerRequests = $derived(
    workspace.scriptApprovals.filter((req) => {
      if (!req.runId) return true;
      const shownInAgents = activeRoute === "agents" && agents.selectedId === `run:${req.runId}`;
      return !shownInAgents;
    }),
  );
</script>

{#if cornerRequests.length}
  <div class="script-approval-stack" role="region" aria-live="polite">
    {#each cornerRequests as request (request.id)}
      <div class="card-wrap">
        <ProjectScriptApprovalStrip
          {request}
          compact
          onview={request.sessionKey ? () => onopen(request.sessionKey!) : null}
        />
      </div>
    {/each}
  </div>
{/if}

<style>
  .script-approval-stack {
    position: fixed;
    bottom: var(--space-16);
    right: var(--space-16);
    z-index: 46;
    display: flex;
    flex-direction: column;
    align-items: flex-end;
    gap: var(--space-8);
    pointer-events: none;
  }
  .card-wrap {
    width: 420px;
    max-width: calc(100vw - 32px);
    pointer-events: auto;
    animation: rise var(--motion-reveal, 180ms) var(--ease-settle, ease-out);
  }
  @keyframes rise {
    from {
      opacity: 0;
      transform: translateY(4px);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .card-wrap {
      animation: none;
    }
  }
</style>
