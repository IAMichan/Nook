<script>
  // The side panel's composer: Nook's shared composer (packages/web-ui, the same one the Tauri app uses) in the
  // panel's look, with its texts from the extension's _locales and, in its row, the model chip as in Nook's own
  // composer on the Mac (`BrainChip`). Under its models, the access on the site in front, as the Mac's model picker holds
  // the agent's access (`ModelPickerOptions`): ask before each step, or act without asking. Pictures only: the panel has
  // no way to read a document. `main.svelte.js` mounts it and passes the panel's state in `panel`.
  import Composer from '@nook/web-ui/Composer.svelte';
  import ModelPicker from '@nook/web-ui/ModelPicker.svelte';
  import { Draft } from '@nook/web-ui/draft.svelte';
  import AgentMark from '@nook/web-ui/AgentMark.svelte';

  let { panel, onsend, onstop, onbrain, onchoosebrain, onaccess, onremovecontext, ontabs, onaddtab, onagents, onsendagent } = $props();

  const t = (key) => globalThis.chrome?.i18n?.getMessage(key) || key;
  const draft = new Draft();
  let composer = $state();

  export function focus() {
    composer?.focus();
  }

  /** Puts a question in the field (a suggestion), ready to send or change. */
  export function fill(text) {
    draft.text = text;
    composer?.focus();
  }

  const texts = {
    placeholder: t('askPlaceholder'),
    field: t('messageField'),
    send: t('send'),
    stop: t('stopAnswer'),
    attach: t('attachImages'),
    removeImage: t('removeImage')
  };

  const modelTexts = { button: t('modelChip'), search: t('modelSearch'), empty: t('modelEmpty') };

  /** The two access levels on a site: the symbol (as the Mac's `PermissionPolicy.symbol`), name and what it allows. */
  const levels = [
    { trusted: false, icon: 'lock', label: t('accessAsk'), help: t('trustOff') },
    { trusted: true, icon: 'shield', label: t('accessTrust'), help: t('trustOn') }
  ];
  /** The level under the pointer, else the chosen one: its name and help show under the choice. */
  let hovered = $state(null);
  const shown = $derived(levels.find((level) => level.trusted === (hovered ?? panel.access?.trusted)) ?? levels[0]);

  /** Picks a level, unless it is the one in use already. */
  function pickAccess(trusted) {
    if (panel.access && panel.access.trusted !== trusted) onaccess(trusted);
  }

  /** The arrows move through the levels as in any radio group: they pick the next one and take the focus to it. */
  function accessKey(event) {
    const by = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[event.key];
    if (!by || !panel.access) return;
    event.preventDefault();
    const index = levels.findIndex((level) => level.trusted === panel.access.trusted);
    const next = (index + by + levels.length) % levels.length;
    pickAccess(levels[next].trusted);
    event.currentTarget.querySelectorAll('button')[next]?.focus();
  }

  /** The footer goes away with the menu (Escape, a click outside): what the pointer was on no longer counts. */
  function forgetHover() {
    return () => (hovered = null);
  }

  function send({ text, images }) {
    onsend(text || (images.length ? t('imageQuestion') : t('contextQuestion')), images);
  }

  // MARK: Context and hand-over

  /** The menu open above the composer: the tabs to add ("@"), or the sessions to hand the draft to. */
  let menu = $state(null);
  let root = $state();

  function toggle(which) {
    menu = menu === which ? null : which;
    if (menu === 'tabs') ontabs?.();
    if (menu === 'agents') onagents?.();
  }

  function addTab(tab) {
    onaddtab?.(tab);
    menu = null;
    composer?.focus();
  }

  /** Hands what is in the field (and what was added) to a session on the Mac; the field empties once it went. */
  async function handOver(session) {
    menu = null;
    if (await onsendagent?.(session, draft.text.trim())) draft.clear();
  }

  const canHandOver = $derived(panel.connected && (!!draft.text.trim() || panel.context.length > 0));

  /** Typing "@" at the start of a word opens the tabs, as an @ in Nook's own composer offers what to mention. */
  $effect(() => {
    const text = draft.text;
    if (text.endsWith('@') && (text.length === 1 || /\s@$/.test(text)) && menu !== 'tabs') {
      draft.text = text.slice(0, -1);
      toggle('tabs');
    }
  });

  const stateLabel = { working: t('agentWorking'), waiting: t('agentWaiting') };
</script>

<svelte:window
  onclick={(e) => menu && !root?.contains(e.target) && (menu = null)}
  onkeydown={(e) => menu && e.key === 'Escape' && ((menu = null), e.stopPropagation())}
/>

<div class="panel-composer">
  <Composer
    bind:this={composer}
    {draft}
    {texts}
    busy={panel.busy}
    disabled={!panel.connected}
    history={panel.history}
    historyKey={panel.conversation}
    escapeStops={true}
    onsend={send}
    onstop={panel.canStop ? onstop : undefined}
  >
    {#snippet top()}
      {#if panel.context.length}
        <div class="context" aria-label={t('contextTitle')}>
          {#each panel.context as item (item.id)}
            <span class="chip" title={item.title}>
              <svg viewBox="0 0 16 16" aria-hidden="true">
                {#if item.kind === 'tab'}
                  <rect x="2" y="3" width="12" height="10" rx="2" /><path d="M2 6h12" />
                {:else if item.kind === 'point'}
                  <circle cx="8" cy="8" r="4.5" /><path d="M8 1.5v3M8 11.5v3M1.5 8h3M11.5 8h3" />
                {:else}
                  <path d="M3 3l4 10 1.5-4.5L13 7Z" />
                {/if}
              </svg>
              <span class="chip-label">{item.title || item.site}</span>
              <button type="button" onclick={() => onremovecontext?.(item.id)} title={t('contextRemove')} aria-label={t('contextRemove')}>
                <svg viewBox="0 0 16 16" aria-hidden="true"><path d="m4.5 4.5 7 7m0-7-7 7" /></svg>
              </button>
            </span>
          {/each}
        </div>
      {/if}
    {/snippet}
    {#snippet extras()}
      <div class="pop" bind:this={root}>
        <button type="button" class="tool" class:open={menu === 'tabs'} onclick={() => toggle('tabs')} disabled={!panel.connected}
                title={t('contextAddTab')} aria-label={t('contextAddTab')} aria-haspopup="menu" aria-expanded={menu === 'tabs'}>
          <svg viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="2.6" /><path d="M10.6 8v1.2a1.9 1.9 0 0 0 3.8 0V8a6.4 6.4 0 1 0-2.5 5.1" /></svg>
        </button>
        <button type="button" class="tool" class:open={menu === 'agents'} onclick={() => toggle('agents')} disabled={!canHandOver}
                title={t('agentSend')} aria-label={t('agentSend')} aria-haspopup="menu" aria-expanded={menu === 'agents'}>
          <svg viewBox="0 0 16 16" aria-hidden="true"><rect x="2.5" y="3" width="11" height="7.5" rx="1.5" /><path d="M1 13h14M8 5v3.2M6.6 6.8 8 8.2l1.4-1.4" /></svg>
        </button>
        {#if menu}
          <div class="pop-menu" role="menu">
            {#if menu === 'tabs'}
              <div class="pop-title">{t('contextTabsTitle')}</div>
              {#each panel.tabs as tab (tab.id)}
                <button type="button" role="menuitem" class="pop-row" onclick={() => addTab(tab)}>
                  <span class="pop-label">{tab.title}</span>
                  <span class="pop-detail">{tab.active ? t('contextThisTab') : tab.site}</span>
                </button>
              {:else}
                <p class="pop-empty">{t('contextNoTabs')}</p>
              {/each}
            {:else}
              <div class="pop-title">{t('agentTitle')}</div>
              {#if panel.agents === null}
                <p class="pop-empty">{t('agentLoading')}</p>
              {:else}
                {#each panel.agents as session (session.id)}
                  <button type="button" role="menuitem" class="pop-row" onclick={() => handOver(session)}>
                    <AgentMark name={session.agent} size={14} letter />
                    <span class="pop-label">{session.title}</span>
                    <span class="pop-detail" class:busy={session.state === 'working'} class:waits={session.state === 'waiting'}>
                      {stateLabel[session.state] ?? session.folder}
                    </span>
                  </button>
                {:else}
                  <p class="pop-empty">{panel.agentsError || t('agentNone')}</p>
                {/each}
              {/if}
            {/if}
          </div>
        {/if}
      </div>
    {/snippet}
    {#snippet controls()}
      {#if panel.brain}
        <ModelPicker
          label={panel.brain.label}
          group={panel.brain.group}
          choices={panel.brain.choices}
          texts={modelTexts}
          disabled={!panel.connected}
          onopen={onbrain}
          onchoose={onchoosebrain}
        >
          {#snippet footer()}
            {#if panel.access}
              <div class="access" {@attach forgetHover}>
                <div class="access-title">{t('accessTitle').replace('$1', panel.access.site)}</div>
                <div class="access-levels" role="radiogroup" aria-label={t('accessTitle').replace('$1', panel.access.site)} onkeydown={accessKey}>
                  {#each levels as level (level.trusted)}
                    <button type="button" role="radio" class:on={panel.access.trusted === level.trusted}
                            aria-checked={panel.access.trusted === level.trusted} title={level.label}
                            tabindex={panel.access.trusted === level.trusted ? 0 : -1}
                            onmouseenter={() => (hovered = level.trusted)} onmouseleave={() => (hovered = null)}
                            onclick={() => pickAccess(level.trusted)}>
                      <svg viewBox="0 0 16 16" aria-hidden="true">
                        {#if level.icon === 'lock'}
                          <rect x="3.5" y="7" width="9" height="6.5" rx="1.5" /><path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2" />
                        {:else}
                          <path d="M8 1.8 13 3.6v4c0 3-2.1 5.3-5 6.6-2.9-1.3-5-3.6-5-6.6v-4Z" /><path d="m5.8 8 1.6 1.6 2.9-3" />
                        {/if}
                      </svg>
                      <span>{level.label}</span>
                    </button>
                  {/each}
                </div>
                <!-- Both texts take their room, only the shown one is visible: the panel grows upward from the chip, so a
                     text of another length would move the levels under the pointer. -->
                <div class="access-help">
                  {#each levels as level (level.trusted)}
                    <p class:shown={level === shown} aria-hidden={level !== shown}>{level.help}</p>
                  {/each}
                </div>
              </div>
            {/if}
          {/snippet}
        </ModelPicker>
      {/if}
    {/snippet}
  </Composer>
</div>

<style>
  /* The shared composer in the panel's tokens (sidepanel.css), which follow the look Nook sends. */
  .panel-composer {
    position: relative;
    --nc-surface: var(--composer);
    --nc-surface-focus: var(--composer);
    --nc-line: var(--field-stroke);
    --nc-line-focus: var(--line2);
    --nc-radius: var(--radius-composer);
    --nc-control-radius: var(--radius-control);
    --nc-chip-radius: var(--radius-chip);
    --nc-menu: var(--surface);
    --nc-menu-radius: var(--radius-panel);
    --nc-pad: var(--space-md) var(--space-md) var(--space-md) var(--space-lg);
    --nc-shadow: 0 1px 0 color-mix(in srgb, var(--paper) 4%, transparent), 0 8px 24px rgb(0 0 0 / 0.12);
    --nc-text: var(--paper);
    --nc-faint: var(--text-tertiary);
    --nc-hover: var(--row-hover);
    --nc-accent: var(--accent);
    --nc-on-accent: var(--on-accent);
    --nc-accent-hover: var(--accent-hover);
    --nc-disabled: var(--smoke);
    --nc-stop: var(--paper);
    --nc-on-stop: var(--canvas);
    --nc-error: var(--coral);
    font: var(--body)/1.45 var(--sans);
  }

  /* What was added to the next question: one chip per item above the field, each with its own ×. */
  .context { display: flex; flex-wrap: wrap; gap: var(--space-xs); padding: 0 var(--space-xs) var(--space-sm); }
  .chip {
    display: inline-flex;
    align-items: center;
    gap: var(--space-xs);
    max-width: 100%;
    height: 24px;
    padding: 0 2px 0 var(--space-sm);
    border: 1px solid var(--line);
    border-radius: var(--radius-chip);
    background: var(--surface);
    color: var(--text-secondary);
    font-size: var(--detail);
  }
  .chip > svg { flex: none; width: 12px; height: 12px; fill: none; stroke: currentColor; stroke-width: 1.5; stroke-linecap: round; stroke-linejoin: round; }
  .chip-label { min-width: 0; max-width: 180px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--text-strong); }
  .chip button {
    display: grid;
    place-items: center;
    width: 18px;
    height: 18px;
    margin: 0;
    padding: 0;
    border: 0;
    border-radius: 4px;
    background: transparent;
    color: var(--text-tertiary);
    cursor: pointer;
  }
  .chip button:hover { background: var(--row-hover); color: var(--text-strong); }
  .chip button svg { width: 10px; height: 10px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; }

  /* The "@" and hand-over buttons beside send, and the menu they open above the composer. */
  .pop { position: static; display: flex; align-items: center; gap: 2px; }
  .tool {
    display: grid;
    place-items: center;
    width: 28px;
    height: 28px;
    margin: 0;
    padding: 0;
    border: 0;
    border-radius: var(--radius-control);
    background: transparent;
    color: var(--text-tertiary);
    cursor: pointer;
  }
  .tool:hover:not(:disabled), .tool.open { background: var(--row-hover); color: var(--paper); }
  .tool:disabled { opacity: .45; cursor: default; }
  .tool:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .tool svg { width: 16px; height: 16px; fill: none; stroke: currentColor; stroke-width: 1.4; stroke-linecap: round; stroke-linejoin: round; }
  .pop-menu {
    position: absolute;
    left: 0;
    right: 0;
    bottom: calc(100% + 8px);
    z-index: 20;
    max-height: min(320px, 60vh);
    overflow-y: auto;
    padding: var(--space-xs);
    border: 1px solid var(--line);
    border-radius: var(--radius-panel);
    background: var(--surface);
    color: var(--text-strong);
    box-shadow: 0 12px 32px rgb(0 0 0 / .28);
  }
  .pop-title { padding: var(--space-sm) var(--space-md) var(--space-xs); color: var(--text-tertiary); font-size: var(--label); font-weight: 500; }
  .pop-row {
    display: flex;
    align-items: center;
    gap: var(--space-md);
    width: 100%;
    min-height: 30px;
    margin: 0;
    padding: var(--space-sm) var(--space-md);
    border: 0;
    border-radius: var(--radius-control);
    background: transparent;
    color: var(--text-strong);
    font: inherit;
    font-size: var(--control);
    text-align: left;
    cursor: pointer;
  }
  .pop-row:hover, .pop-row:focus-visible { background: var(--row-hover); outline: none; }
  .pop-label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .pop-detail { flex: none; max-width: 40%; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--text-tertiary); font-size: var(--caption); }
  .pop-detail.busy { color: var(--blue); }
  .pop-detail.waits { color: var(--amber); }
  .pop-empty { margin: 0; padding: var(--space-sm) var(--space-md) var(--space-md); color: var(--text-tertiary); font-size: var(--detail); }

  /* The access under the models: as the Mac's access panel, the levels side by side in a well, the one in use filled,
     and under them what the one shown allows. */
  .access { display: flex; flex-direction: column; gap: var(--space-sm); padding: var(--space-md); }
  .access-title { color: var(--text-tertiary); font-size: var(--label); font-weight: 500; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .access-levels { display: flex; gap: 2px; padding: 2px; border-radius: var(--radius-control); background: var(--smoke); }
  .access-levels button {
    flex: 1;
    display: flex;
    align-items: center;
    justify-content: center;
    gap: var(--space-sm);
    min-width: 0;
    height: 28px;
    margin: 0;
    padding: 0 var(--space-md);
    border: 0;
    border-radius: var(--radius-chip);
    background: transparent;
    color: var(--text-secondary);
    font: inherit;
    font-size: var(--detail);
    cursor: pointer;
  }
  .access-levels button.on { background: color-mix(in srgb, var(--paper) 12%, transparent); color: var(--paper); }
  .access-levels button:hover:not(.on) { color: var(--paper); }
  .access-levels button:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px; }
  .access-levels svg { flex: none; width: 14px; height: 14px; fill: none; stroke: currentColor; stroke-width: 1.5; stroke-linecap: round; stroke-linejoin: round; }
  .access-levels span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .access-help { display: grid; color: var(--text-tertiary); font-size: var(--label); line-height: 1.35; }
  .access-help p { grid-area: 1 / 1; margin: 0; visibility: hidden; }
  .access-help p.shown { visibility: visible; }
</style>
