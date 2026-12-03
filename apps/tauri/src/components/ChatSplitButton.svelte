<!-- Header trigger to open an app, Nook's browser or a terminal beside the Nook chat with a draggable divider. -->
<script lang="ts">
  import { tr } from "../lib/i18n.svelte";
  import { nook } from "../lib/state.svelte";
  import { chatSplit } from "../lib/chat-split.svelte";
  import { filterChatSideApps, resolveChatSideApp } from "../lib/chat-split";
  import Dropdown from "./ui/Dropdown.svelte";
  import DropdownRow from "./ui/DropdownRow.svelte";
  import Ico from "./ui/Ico.svelte";
  import { tip } from "./ui/tip";

  let open = $state(false);
  let query = $state("");
  const canUseTools = $derived(!!nook.info?.capabilities.terminals);
  const matchingApps = $derived(filterChatSideApps(query));
  const customApp = $derived.by(() => {
    const trimmed = query.trim();
    if (!trimmed) return null;
    const resolved = resolveChatSideApp(trimmed);
    if (!resolved) return null;
    return matchingApps.some((a) => a.id === resolved.id) ? null : resolved;
  });

  function submitQuery(close: () => void) {
    const resolved = resolveChatSideApp(query);
    if (resolved) {
      chatSplit.openApp(resolved);
      query = "";
      close();
      return;
    }
    if (matchingApps.length === 1) {
      chatSplit.openApp(matchingApps[0]);
      query = "";
      close();
    }
  }
</script>

<Dropdown bind:open below align="right" width={264} label={tr("Naast de chat openen", "Open beside chat")} onopen={() => (query = "")}>
  {#snippet trigger({ toggle })}
    <button
      type="button"
      class="ghost icon-button side-btn"
      class:on={chatSplit.open}
      aria-haspopup="dialog"
      aria-expanded={open}
      use:tip={tr("Naast de chat openen", "Open beside chat")}
      aria-label={tr("Naast de chat openen", "Open beside chat")}
      onclick={toggle}
    >
      <Ico name="panel-right" size={15} />
    </button>
  {/snippet}
  {#snippet children({ close })}
    <div class="dd-header">{tr("Naast de chat", "Beside the chat")}</div>
    {#if canUseTools}
      <DropdownRow
        symbol="globe"
        title={tr("Browser van Nook", "Nook's browser")}
        chosen={chatSplit.kind === "browser"}
        onclick={() => { chatSplit.openBrowser(); close(); }}
      />
      <DropdownRow
        symbol="terminal"
        title={tr("Terminal", "Terminal")}
        chosen={chatSplit.kind === "terminal"}
        onclick={() => { chatSplit.openTerminal(); close(); }}
      />
    {/if}
    {#if chatSplit.open}
      <DropdownRow
        symbol="square"
        title={tr("Deelvenster sluiten", "Close side pane")}
        onclick={() => { chatSplit.close(); close(); }}
      />
    {/if}

    <div class="dd-divider"></div>
    <div class="dd-header">{tr("Apps en websites", "Apps & websites")}</div>
    <form class="app-search" onsubmit={(e) => { e.preventDefault(); submitQuery(close); }}>
      <input
        type="text"
        class="app-input"
        bind:value={query}
        placeholder={tr("Zoek app of typ https://…", "Find app or type https://…")}
        aria-label={tr("Zoek app of webadres", "Find app or web address")}
      />
    </form>

    {#if customApp}
      <DropdownRow
        symbol="globe"
        title={customApp.title}
        detail={customApp.url}
        onclick={() => { chatSplit.openApp(customApp); query = ""; close(); }}
      />
    {/if}

    <div class="app-list">
      {#each matchingApps as app (app.id)}
        <DropdownRow
          symbol={app.symbol}
          title={app.title}
          chosen={chatSplit.app?.id === app.id}
          onclick={() => { chatSplit.openApp(app); query = ""; close(); }}
        />
      {/each}
      {#if !matchingApps.length && !customApp}
        <div class="empty">{tr("Geen overeenkomende app. Typ een https://-adres om het te openen.", "No matching app. Type an https:// address to open it.")}</div>
      {/if}
    </div>
  {/snippet}
</Dropdown>

<style>
  .side-btn { display: grid; place-items: center; width: 28px; height: 28px; padding: 0; border: 0; border-radius: var(--radius-control); color: var(--text2); pointer-events: auto; }
  .side-btn:hover { background: var(--row-hover); color: var(--paper); }
  .side-btn.on { background: var(--smoke); color: var(--paper); }
  .dd-divider { height: 1px; margin: var(--space-4) var(--space-4); background: var(--hairline); }
  .app-search { padding: var(--space-4) var(--space-6) var(--space-6); }
  .app-input { width: 100%; box-sizing: border-box; padding: var(--space-6) var(--space-8); border: 1px solid var(--line2); border-radius: var(--radius-control); background: var(--surface); color: var(--paper); font: var(--text-detail); }
  .app-input:focus { outline: none; border-color: var(--paper); }
  .app-list { max-height: 240px; overflow-y: auto; display: flex; flex-direction: column; }
  .empty { padding: var(--space-8); font: var(--text-detail); color: var(--text3); }
</style>
