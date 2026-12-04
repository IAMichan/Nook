<script lang="ts">
  // Het venster naast de balk: een aanbod van meedenken als korte zin ("Zal ik dit in je agenda zetten?"), en de pil
  // van Flow terwijl je dicteert. Wijs naar het aanbod voor het hele voorstel met Doe maar, Nee of Niet in deze app.
  import { services, serviceEvents, type Nudge, type VoiceEvent } from "../../lib/services";
  import { tr } from "../../lib/i18n.svelte";
  import Orb from "../../components/Orb.svelte";
  import NoticeOk from "../../components/NoticeOk.svelte";

  let nudge = $state<Nudge | null>(null);
  let flow = $state<VoiceEvent | null>(null);
  let open = $state(false);
  let hideTimer: ReturnType<typeof setTimeout> | undefined;

  $effect(() => {
    document.body.classList.add("bar");
    services.nudge().then((n) => (nudge = n));
    const a = serviceEvents.onNudge((n) => {
      nudge = n;
      open = false;
    });
    const b = serviceEvents.onFlow((e) => {
      clearTimeout(hideTimer);
      flow = e;
      if (e.phase === "idle" || e.phase === "error") {
        hideTimer = setTimeout(() => {
          flow = null;
          if (!nudge) services.asideHide();
        }, e.phase === "error" ? 4000 : 1200);
      }
    });
    return () => {
      a.then((f) => f());
      b.then((f) => f());
    };
  });

  async function expand(on: boolean) {
    if (!nudge || open === on) return;
    open = on;
    await services.asideExpand(on);
  }

  async function answer(kind: "yes" | "open" | "no" | "mute" | "later") {
    if (!nudge) return;
    const id = nudge.id;
    open = false;
    await services.asideExpand(false);
    await services.answerNudge(id, kind);
  }

  const flowLine = $derived(
    !flow ? "" :
    flow.phase === "listening" ? (flow.text || tr("Luistert…", "Listening…")) :
    flow.phase === "working" ? tr("Netjes maken…", "Tidying up…") :
    flow.phase === "error" ? (flow.error ?? tr("Dat lukte niet.", "That didn't work.")) :
    flow.result ? tr("Geplakt", "Pasted") : tr("Niets gehoord", "Nothing heard"),
  );
</script>

<div class="aside">
  {#if flow}
    <div class="pill flow" class:error={flow.phase === "error"}>
      <span class="mic" class:live={flow.phase === "listening"} style="--l:{flow.level}"></span>
      <span class="line">{flowLine}</span>
      {#if flow.phase === "listening"}
        <button class="ghost x" title={tr("Annuleren (Esc)", "Cancel (Esc)")} onclick={() => services.flowCancel()}>✕</button>
      {/if}
    </div>
  {:else if nudge}
    <!-- svelte-ignore a11y_no_static_element_interactions -->
    <div class="card" class:open onmouseenter={() => expand(true)} onmouseleave={() => expand(false)}>
      <div class="pill">
        <Orb size={18} mood="seen" />
        <span class="line">{nudge.line}</span>
        {#if !open}
          <button type="button" class="view-btn" onclick={() => expand(true)}>{tr("Bekijk", "View")}</button>
        {/if}
        <NoticeOk compact onclick={() => answer("later")} />
      </div>
      {#if open}
        <div class="detail">
          <div class="context faint">{tr("Ik dacht mee · {app}", "A thought · {app}", { app: nudge.app })}</div>
          <p>{nudge.body || tr("Zal ik dit voor je doen?", "Shall I do this for you?")}</p>
          {#if nudge.actions.length}
            <ul>
              {#each nudge.steps.length ? nudge.steps : nudge.actions.map((a) => a.tool.replaceAll("_", " ")) as step, i (i)}<li>{step}</li>{/each}
            </ul>
          {/if}
          <div class="buttons">
            <button class="primary" onclick={() => answer(nudge!.actions.length ? "yes" : "open")}>{nudge.actions.length ? tr("Doe maar", "Go ahead") : tr("Handig", "Handy")}</button>
            <button onclick={() => answer("no")}>{tr("Nee", "No")}</button>
            <button class="ghost" onclick={() => answer("mute")}>{tr("Niet in deze app", "Not in this app")}</button>
          </div>
        </div>
      {/if}
    </div>
  {/if}
</div>

<style>
  .aside { width: 100vw; height: 100vh; display: flex; align-items: flex-start; }
  .card { width: 100%; }
  .pill { display: flex; align-items: center; gap: 8px; background: var(--notch); border-radius: 999px; padding: 8px 10px 8px 12px; height: 38px; border: 1px solid var(--line2); }
  .line { flex: 1; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .x { padding: 2px 6px; font: var(--text-label); }
  .view-btn { height: 26px; padding: 0 var(--space-10); border-radius: 999px; border: 1px solid var(--line2); background: var(--graphite); color: var(--paper); font: var(--text-detail); font-weight: 500; cursor: pointer; flex: none; }
  .view-btn:hover { background: var(--smoke); }
  .card.open .pill { border-radius: var(--radius-conversation-card) var(--radius-conversation-card) 0 0; border-bottom-color: transparent; }
  .detail { background: var(--notch); border: 1px solid var(--line2); border-top: none; border-radius: 0 0 var(--radius-conversation-card) var(--radius-conversation-card); padding: 4px 14px 14px; max-height: 250px; overflow-y: auto; }
  .context { font: var(--text-label); text-transform: uppercase; letter-spacing: 0.04em; }
  .detail p { margin: 6px 0; line-height: 1.45; }
  .detail ul { margin: 0 0 8px; padding-left: 18px; color: var(--text2); }
  .buttons { display: flex; gap: 6px; flex-wrap: wrap; }
  .flow .mic { width: 10px; height: 10px; border-radius: 50%; background: var(--text3); flex: none; }
  .flow .mic.live { background: var(--coral); box-shadow: 0 0 calc(4px + var(--l) * 14px) var(--coral); }
  .flow.error .line { color: var(--coral); }
</style>
