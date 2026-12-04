<script lang="ts">
  // Een sessie die Nook zelf draait, in de tab Agents (`AgentRunPanel` op de Mac): het hele gesprek, toestemming,
  // stoppen, vervolgberichten en de keuzes voor de volgende beurt. Alles wat je anders in een terminal doet, gebeurt hier.
  import { untrack } from "svelte";
  import { agents } from "../../../lib/agents.svelte";
  import { tr } from "../../../lib/i18n.svelte";
  import { toast } from "../../../lib/toast.svelte";
  import { buildSessionLink } from "../../../lib/workspace/session-link";
  import { ask } from "../../../lib/confirm.svelte";
  import { save as saveDialog } from "@tauri-apps/plugin-dialog";
  import { sessionFileName, sessionMarkdown } from "../../../lib/workspace/session-export";
  import { isActive, isScratch, projectName, toolsApi, workspaceApi, type RunEvent } from "../../../lib/workspace/api";
  import { openFolderInTerminal } from "../../../lib/workspace/open-in";
  import { locateFolderForRun } from "../../../lib/workspace/relocation-actions";
  import { workspace } from "../../../lib/workspace/store.svelte";
  import { oneLine } from "../../../lib/workspace/timeline";
  import Ico from "../../../components/ui/Ico.svelte";
  import ActionSuggestionBar from "../../../components/ActionSuggestionBar.svelte";
  import Dropdown from "../../../components/ui/Dropdown.svelte";
  import DropdownRow from "../../../components/ui/DropdownRow.svelte";
  import { openNewSessionIn } from "../new-session.svelte";
  import ApprovalCard from "../ApprovalCard.svelte";
  import QuestionCard from "../QuestionCard.svelte";
  import ContextBreakdown from "./ContextBreakdown.svelte";
  import ConnectorSignInBanner from "./ConnectorSignInBanner.svelte";
  import ConnectorSignInGroup from "./ConnectorSignInGroup.svelte";
  import GoalStrip from "./GoalStrip.svelte";
  import GuestStrip from "./GuestStrip.svelte";
  import ProjectScriptApprovalStrip from "./ProjectScriptApprovalStrip.svelte";
  import ResourceWaitStrip from "./ResourceWaitStrip.svelte";
  import TaskChecklist from "../../../components/TaskChecklist.svelte";
  import RunComposer from "./RunComposer.svelte";
  import SessionProjectPicker from "./SessionProjectPicker.svelte";
  import SessionSidePanel from "./SessionSidePanel.svelte";
  import SideChatStrip, { type SideChatItem } from "./SideChatStrip.svelte";
  import { sidePanel } from "./side-panel.svelte";
  import { guestShares } from "../../../lib/workspace/guest-shares.svelte";
  import { onCommands } from "../../../lib/commands";
  import { collectOutputs, hasNewOutput, opensByItself, outputSignature } from "../../../lib/workspace/session-outputs";
  import { allOtherProjects, multiProjectLabel, projectTooltip } from "../../../lib/workspace/project-sources";
  import { homeDir } from "@tauri-apps/api/path";
  import { OPEN_FILE_EVENT, parseFileLink, resolveFileTarget } from "../../../lib/workspace/file-links";
  import Timeline from "./Timeline.svelte";
  import SessionAnnouncer from "../../../components/SessionAnnouncer.svelte";
  import { live as liveStep } from "../../../lib/workspace/timeline";

  let {
    runId,
    snoozedUntil = null,
    onsnoozeuntilneeded,
    onwake,
    ongone,
  }: {
    runId: string;
    snoozedUntil?: number | null;
    onsnoozeuntilneeded?: () => void;
    onwake?: () => void;
    ongone: () => void;
  } = $props();

  let renaming = $state(false);
  let titleDraft = $state("");
  let revertTarget = $state<RunEvent | null>(null);
  let revertError = $state<string | null>(null);
  let revertRollsBackConversation = $state(false);
  let reverting = $state(false);
  let editTarget = $state<RunEvent | null>(null);
  let editError = $state<string | null>(null);
  let editCanRevertFiles = $state(false);
  let editWorking = $state(false);
  let confirmDelete = $state(false);
  let composer = $state<ReturnType<typeof RunComposer>>();
  let sideChatsByRun = $state<Record<string, SideChatItem[]>>({});

  const run = $derived(workspace.run(runId));
  const events = $derived(workspace.timelines[runId] ?? []);
  const sideChats = $derived(sideChatsByRun[runId] ?? []);
  const connectorSignIns = $derived(workspace.connectorSignIns(runId));
  const scriptApproval = $derived(workspace.scriptApprovalForRun(runId));
  const panel = $derived(sidePanel.forRun(runId));

  /** Runs a quick `/btw` or `/side` side question with session context without interrupting the main agent (AG-61). */
  async function askSideChat(question: string) {
    const targetRun = runId;
    const id = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
    const entry: SideChatItem = { id, question, answer: null, error: null, model: null, loading: true };
    sideChatsByRun = { ...sideChatsByRun, [targetRun]: [entry, ...(sideChatsByRun[targetRun] ?? [])] };
    try {
      const reply = await workspaceApi.sideChat(targetRun, question);
      const list = sideChatsByRun[targetRun] ?? [];
      sideChatsByRun = {
        ...sideChatsByRun,
        [targetRun]: list.map((item) =>
          item.id === id ? { ...item, answer: reply.answer, model: reply.model, loading: false } : item,
        ),
      };
    } catch (e) {
      const list = sideChatsByRun[targetRun] ?? [];
      sideChatsByRun = {
        ...sideChatsByRun,
        [targetRun]: list.map((item) =>
          item.id === id ? { ...item, error: String(e), loading: false } : item,
        ),
      };
    }
  }

  function dismissSideChat(id: string) {
    const targetRun = runId;
    const next = (sideChatsByRun[targetRun] ?? []).filter((item) => item.id !== id);
    sideChatsByRun = { ...sideChatsByRun, [targetRun]: next };
  }
  const sessionKey = $derived(`run:${runId}`);
  const approvals = $derived(agents.approvals.filter((a) => a.sessionKey === sessionKey));
  const question = $derived(agents.questionFor(sessionKey));
  const showHeaderContext = $derived.by(() => {
    if (!run) return false;
    if (run.compacting) return true;
    const win = run.usage.contextWindow ?? 0;
    const used = run.usage.contextTokens ?? 0;
    if (win <= 0 || used <= 0) return false;
    const frac = used / win;
    const threshold = Math.min(350_000, win * 0.8);
    const pressure = threshold > 0 ? used / threshold : frac;
    return frac > 0.6 || pressure > 0.8;
  });

  // Only another run (or one that just got a repository) loads again: reading the run itself here would re-run this,
  // with a full git refresh, on every workspace update.
  const hasRepo = $derived(!!run?.repoRoot);
  $effect(() => {
    const id = runId;
    const repo = hasRepo;
    untrack(() => {
      workspace.loadTimeline(id);
      if (repo) workspaceApi.git(id, true).catch(() => {});
    });
  });

  const scratch = $derived(isScratch(run?.projectPath));
  /// The agent's newest answer, for the suggested steps above the composer.
  const suggestionTurn = $derived.by(() => {
    const last = [...events].reverse().find((e) => e.kind === "assistant");
    return last ? { conversation: `run:${runId}`, message: last.id, date: last.date } : null;
  });

  // F2 in the Agents tab (`session.rename`): the name field opens in this header.
  $effect(() => {
    const on = (e: Event) => {
      if ((e as CustomEvent<string>).detail === `run:${runId}` && run) { titleDraft = run.title; renaming = true; }
    };
    window.addEventListener("nook-agents-rename", on);
    return () => window.removeEventListener("nook-agents-rename", on);
  });

  // Read every three seconds while the session works and is on screen; nothing is kept.
  let usage = $state<{ cpuPercent: number; memoryBytes: number; processes: number } | null>(null);
  const working = $derived(!!run && isActive(run.status));
  $effect(() => {
    usage = null;
    if (!working) return;
    const id = runId;
    let stopped = false;
    const read = () => workspaceApi.resources(id).then((u) => { if (!stopped && u) usage = u; }).catch(() => {});
    read();
    const timer = setInterval(read, 3000);
    return () => { stopped = true; clearInterval(timer); };
  });

  /// "12 % · 340 MB" (`ResourceUsage.label`).
  function usageLabel(u: { cpuPercent: number; memoryBytes: number }): string {
    const cpu = u.cpuPercent < 10 ? u.cpuPercent.toFixed(1) : String(Math.round(u.cpuPercent));
    const mb = u.memoryBytes / 1_048_576;
    return `${cpu} % · ${mb >= 1024 ? `${(mb / 1024).toFixed(1)} GB` : `${Math.round(mb)} MB`}`;
  }
  const kept = $derived(!!run && (workspace.settings?.favoriteProjects ?? []).includes(run.projectPath));

  async function keepScratch() {
    if (!run) return;
    const done = await workspace.act(() => workspaceApi.keepScratch(run!.projectPath));
    if (done !== undefined) toast.success(tr("De map is nu een project", "The folder is a project now"));
  }

  /// "Make it a git repository": git init in its folder, after asking (`agents.scratch.gitInitQuestion`).
  async function initGit() {
    if (!run) return;
    const yes = await ask({
      question: tr("Een git-repository maken in deze map?", "Create a git repository in this folder?"),
      detail: tr("Nook draait git init in {folder}. Branches en diffs werken dan hier ook.", "Nook runs git init in {folder}. Branches and diffs then work here too.", { folder: run.workingDirectory }),
      confirmTitle: tr("Maak git-repository", "Create git repository"),
    });
    if (!yes) return;
    try {
      await workspaceApi.initGit(run.workingDirectory);
      if (!kept) await workspaceApi.keepScratch(run.projectPath).catch(() => {});
      await workspace.refresh();
      toast.success(tr("Git-repository gemaakt", "Git repository created"));
    } catch (e) {
      toast.error(tr("Kon geen git-repository maken", "Couldn't create a git repository"), e);
    }
  }

  /// The session as Markdown (`SessionExport`), copied or saved where you choose.
  function markdown(): string {
    const r = run!;
    return sessionMarkdown(r, events, workspace.provider(r.provider)?.name ?? r.provider, scratch ? tr("Geen project", "No project") : projectName(r.projectPath));
  }

  async function copyMarkdown() {
    try {
      await navigator.clipboard.writeText(markdown());
      toast.success(tr("Sessie gekopieerd", "Session copied"), tr("Tekst gekopieerd als Markdown.", "Text copied as Markdown."));
    } catch (e) {
      toast.error(tr("Kon de sessie niet kopiëren", "Could not copy the session"), e);
    }
  }

  // `nook://session/<id>?title=…` (`SessionLink`): pasted on a composer it becomes this session's mention, opened
  // elsewhere it opens this session.
  async function copySessionLink() {
    const link = run ? buildSessionLink(run.id, run.title) : null;
    if (!link) return;
    try {
      await navigator.clipboard.writeText(link);
      toast.success(tr("Sessielink gekopieerd", "Session link copied"), tr("Plak hem in een composer om naar deze sessie te verwijzen.", "Paste it in a composer to point at this session."));
    } catch (e) {
      toast.error(tr("Kon de link niet kopiëren", "Could not copy the link"), e);
    }
  }

  async function exportMarkdown() {
    if (!run) return;
    try {
      const path = await saveDialog({ defaultPath: sessionFileName(run.title), filters: [{ name: "Markdown", extensions: ["md"] }] });
      if (!path) return;
      await workspaceApi.saveMarkdown(path, markdown());
      toast.success(tr("Sessie geëxporteerd", "Session exported"));
    } catch (e) {
      toast.error(tr("Kon de sessie niet exporteren", "Could not export the session"), e);
    }
  }

  async function shareWithGuest() {
    if (!run) return;
    try {
      const link = await guestShares.share(runId);
      await navigator.clipboard.writeText(link);
      toast.success(
        tr("Gastlink gekopieerd", "Guest link copied"),
        tr(
          "Stuur hem naar één persoon. Hij werkt 24 uur, zolang deze computer aan staat, tot je stopt met delen.",
          "Send it to one person. It works for 24 hours, while this computer is on, until you stop sharing.",
        ),
      );
    } catch (e) {
      toast.error(tr("Kon deze sessie niet delen", "Could not share this session"), e);
    }
  }

  async function rename() {
    renaming = false;
    if (titleDraft.trim()) await workspace.act(() => workspaceApi.rename(runId, titleDraft.trim()));
  }

  const regeneratingTitle = $derived(workspace.isRegeneratingTitle(runId));
  async function regenerateTitle() {
    if (regeneratingTitle) return;
    try {
      await workspace.regenerateTitle(runId);
      toast.success(tr("Titel bijgewerkt", "Title updated"));
    } catch (e) {
      toast.error(tr("Kon de titel niet opnieuw genereren", "Could not regenerate title"), e);
    }
  }

  function canEditEvent(e: RunEvent): boolean {
    if (!run || isActive(run.status)) return false;
    if (!workspace.provider(run.provider)?.capabilities.canRollbackConversation) return false;
    return run.checkpoints.some((c) => c.date <= e.date && !!c.conversation);
  }

  async function askRevert(e: RunEvent) {
    editTarget = null;
    confirmDelete = false;
    revertError = null;
    const [can, canConv] = await Promise.all([
      workspaceApi.canRevert(runId, e.date, false).catch(() => false),
      workspaceApi.canRevert(runId, e.date, true).catch(() => false),
    ]);
    revertRollsBackConversation = canConv;
    revertTarget = e;
    if (!can) revertError = tr("Terugzetten kan alleen bij een sessie in een eigen worktree die niet bezig is.", "Restoring only works for a session in its own worktree that isn't busy.");
  }

  async function revert() {
    if (!revertTarget || reverting || revertError) return;
    reverting = true;
    const rollsBack = revertRollsBackConversation;
    try {
      await workspaceApi.revert(runId, revertTarget.date, false);
      revertTarget = null;
      await workspace.loadTimeline(runId);
      agents.confirm(
        rollsBack
          ? tr("Bestanden en gesprek teruggezet naar een eerder punt. De agent weet niets meer van de latere berichten.", "Files and conversation restored to an earlier point. The agent no longer remembers the later messages.")
          : tr("Bestanden teruggezet naar een eerder punt.", "Files restored to an earlier point."),
      );
    } catch (e) {
      revertError = String(e);
    }
    reverting = false;
  }

  async function askEdit(e: RunEvent) {
    revertTarget = null;
    confirmDelete = false;
    editError = null;
    const [canConv, canFiles] = await Promise.all([
      workspaceApi.canRevert(runId, e.date, true).catch(() => false),
      workspaceApi.canRevert(runId, e.date, false).catch(() => false),
    ]);
    editCanRevertFiles = canFiles;
    editTarget = e;
    if (!canConv) editError = tr("Deze sessie kan niet terug tot vóór dit bericht.", "This session can't go back to before this message.");
  }

  async function editFromHere(revertingFiles: boolean) {
    if (!editTarget || editWorking || editError) return;
    const target = editTarget;
    editWorking = true;
    try {
      await workspaceApi.revert(runId, target.date, !revertingFiles);
      editTarget = null;
      await workspace.loadTimeline(runId);
      composer?.loadEdited(target.text);
      agents.confirm(
        revertingFiles
          ? tr("Bestanden en gesprek teruggezet naar een eerder punt. De agent weet niets meer van de latere berichten.", "Files and conversation restored to an earlier point. The agent no longer remembers the later messages.")
          : tr("Teruggegaan tot vóór je bericht. De bestanden zijn gebleven zoals ze waren.", "Went back to before your message. The files stayed as they were."),
      );
    } catch (e) {
      editError = String(e);
    }
    editWorking = false;
  }

  /// A new session from this one (`fork`): the whole conversation, or up to a message (`keep`), then opened.
  async function fork(keep?: number) {
    const id = await workspace.act(() => workspaceApi.fork(runId, keep));
    if (id) agents.select(`run:${id}`);
  }

  function forkAt(e: RunEvent, through: boolean) {
    const index = events.findIndex((x) => x.id === e.id);
    if (index >= 0) fork(through ? index + 1 : index);
  }

  async function remove() {
    confirmDelete = false;
    const done = await workspace.act(() => workspaceApi.remove(runId));
    if (done !== undefined) ongone();
  }

  /// "Carry out plan": Agent mode, then the plan is carried out; with steps left out, the kept plan goes along. "In a new
  /// session": a fork carries it out, with the whole plan in its first message (a fork's summary cuts long messages).
  async function implement(plan: string, kept: string | null = null, inNew = false) {
    const prompt = "Implement the plan above.";
    if (inNew) {
      const id = await workspace.act(() => workspaceApi.fork(runId));
      if (!id) return;
      await workspace.act(async () => {
        await workspaceApi.configure(id, { mode: "agent" });
        await workspaceApi.send(id, prompt + "\n\n" + plan);
      });
      agents.select(`run:${id}`);
      return;
    }
    await workspace.act(async () => {
      await workspaceApi.configure(runId, { mode: "agent" });
      await workspaceApi.send(runId, kept ? prompt + "\n\n" + kept : prompt);
    });
  }

  function openChanges(file: string | null = null) {
    workspaceApi.markReviewed(runId).catch(() => {});
    sidePanel.openTool(runId, "changes", { changesFile: file });
  }

  function toggleChanges() {
    if (panel.open && panel.active === "changes") {
      sidePanel.close(runId);
    } else {
      openChanges();
    }
  }

  function openFileFromTimeline(path: string) {
    if (run?.repoRoot) openChanges(path);
    else sidePanel.openTool(runId, "file", { filePath: path });
  }

  // Outputs (`SessionOutputs`): a plan, design, PDF, image or video the agent makes this turn opens the Outputs tab by itself
  // (a document only when it handed it over); what you have not looked at yet puts a dot on the panel's button. Outputs
  // that were there when the session opened do neither.
  const outputs = $derived(collectOutputs(events, run?.tasks, run?.workingDirectory));
  let handled: Set<string> | null = null;
  let seen = $state(new Set<string>());
  $effect(() => {
    const list = outputs;
    const known = handled ?? new Set(list.map(outputSignature));
    if (!handled) { handled = known; seen = new Set(known); return; }
    const turn = [...events].reverse().find((e) => e.kind === "user");
    const turnStart = turn ? Date.parse(turn.date) || null : null;
    const fresh = list.filter((o) => !known.has(outputSignature(o)));
    for (const o of fresh) known.add(outputSignature(o));
    if (!run || !isActive(run.status)) return;
    const first = fresh.find((o) => opensByItself(o, turnStart));
    if (first) sidePanel.openTool(runId, "outputs", { outputId: first.id });
  });
  // Looking at the Outputs tab (or the panel closed on another tab) is what clears the dot.
  $effect(() => {
    if (panel.open && panel.active === "outputs") seen = new Set(outputs.map(outputSignature));
  });
  const unseenOutputs = $derived(hasNewOutput(outputs.filter((o) => o.kind !== "tasks"), seen));

  // A file the agent named in its answer (`FileLink`): opened in the File tab at its line. A relative name that is not
  // right in the folder is looked up below it (`FileLinks.locate`).
  $effect(() => {
    const take = async (e: Event) => {
      const { raw, base } = (e as CustomEvent<{ raw: string; base: string }>).detail;
      const dir = run?.workingDirectory;
      if (!dir || base !== dir) return;
      const target = parseFileLink(raw);
      if (!target) return;
      const home = await homeDir().catch(() => "");
      const resolved = resolveFileTarget(target, dir, home);
      if (!resolved) return;
      let path = resolved.path;
      if (!/^(~|\/|[A-Za-z]:|\\)/.test(target.path)) {
        const name = target.path.replace(/^\.[\\/]/, "").replace(/\\/g, "/");
        const hits = await workspaceApi.files(dir, name.split("/").pop() ?? name).catch(() => [] as string[]);
        const exact = hits.find((h) => h === name);
        const nearby = exact ?? hits.find((h) => h.endsWith("/" + name));
        if (nearby && nearby !== name) path = resolveFileTarget({ path: nearby }, dir)?.path ?? path;
      }
      sidePanel.openTool(runId, "file", { filePath: path, fileLine: resolved.line ?? null, fileEndLine: resolved.endLine ?? null });
    };
    window.addEventListener(OPEN_FILE_EVENT, take);
    return () => window.removeEventListener(OPEN_FILE_EVENT, take);
  });

  // The panel's key commands (`terminal.toggle`, `diff.toggle`, `sessionPanel.toggle`, `panel.reopenClosed`, `tab.close`),
  // from the rules in `lib/keybindings.ts` so a rebound key works.
  $effect(() => onCommands({
    "terminal.toggle": () => { if (!run?.workingDirectory) return false; sidePanel.toggleTool(runId, "terminal"); },
    "diff.toggle": () => { if (!run?.workingDirectory) return false; sidePanel.toggleTool(runId, "changes"); },
    "sessionPanel.toggle": () => { sidePanel.toggle(runId); },
    "sidePanel.toggle": () => { sidePanel.toggle(runId); },
    "panel.reopenClosed": () => sidePanel.reopenClosed(runId),
    "tab.close": () => {
      const state = sidePanel.forRun(runId);
      if (!state.open || state.active === "picker") return false;
      sidePanel.closeTab(runId, state.active);
    },
  }));

  async function runCode(command: string, title: string | null) {
    if (!run?.workingDirectory) return;
    try {
      if (command) {
        const opened = await toolsApi.openTerminal(run.workingDirectory, command, title);
        sidePanel.openTool(runId, "terminal", { terminalId: opened.id });
      } else {
        sidePanel.openTool(runId, "terminal");
      }
    } catch (e) {
      toast.error(tr("Kon terminal niet openen", "Could not open terminal"), e);
    }
  }
</script>

{#if !run}
  <p class="faint">{tr("Deze sessie bestaat niet meer.", "This session no longer exists.")}</p>
{:else}
  <div class="panel">
    <!-- The session's header (`AgentRunPanel.header`): "project / title ⌄" (the project opens a new session in it, a
         double-click on the name renames it, the chevron holds the session's actions), then on the right the branch
         button and the two panel toggles. -->
    <header class="thread-head">
      {#if scratch}
        <span class="crumb" title={run.workingDirectory}>{tr("Geen project", "No project")}</span>
      {:else}
        {@const allExtras = allOtherProjects(run.extraProjects, run.otherProjects)}
        <button class="crumb" title={projectTooltip(run.workingDirectory, allExtras)} onclick={() => openNewSessionIn(run.projectPath)}>{multiProjectLabel(projectName(run.projectPath), allExtras)}</button>
      {/if}
      <span class="slash">/</span>
      {#if renaming}
        <!-- svelte-ignore a11y_autofocus -->
        <input class="title-input" bind:value={titleDraft} placeholder={tr("Naam van de sessie", "Session name")} autofocus
          onkeydown={(e) => { if (e.key === "Enter") rename(); if (e.key === "Escape") renaming = false; }} onblur={rename} />
      {:else}
        {#if regeneratingTitle}
          <span
            class="title regenerating"
            title={tr("Nieuwe titel schrijven…", "Writing a new title…")}
            aria-label={tr("{title}, nieuwe titel wordt geschreven", "{title}, writing a new title", { title: run.title })}
          >{run.title}</span>
        {:else}
          <span class="title" role="button" tabindex="-1" title={tr("Dubbelklik om de naam te wijzigen", "Double-click to rename")} ondblclick={() => { titleDraft = run.title; renaming = true; }}>{run.title}</span>
        {/if}
        <Dropdown width={264} below label={tr("Meer", "More")}>
          {#snippet trigger({ toggle, open })}
            <button class="head-chev" class:lit={open} onclick={toggle} aria-expanded={open} title={tr("Meer", "More")} aria-label={tr("Meer", "More")}><Ico name="chevron-down" size={11} stroke={2.6} /></button>
          {/snippet}
          {#snippet children({ close })}
            {@const busy = isActive(run.status) ? tr("Stop de agent eerst.", "Stop the agent first.") : undefined}
            {#if isActive(run.status)}
              <DropdownRow symbol="circle-stop" title={tr("Stop", "Stop")} onclick={() => { close(); workspace.act(() => workspaceApi.stop(runId)); }} />
            {:else if run.status === "failed" || run.status === "stopped"}
              <DropdownRow symbol="rotate-ccw" title={tr("Opnieuw", "Retry")} onclick={() => { close(); workspace.act(() => workspaceApi.retry(runId)); }} />
            {/if}
            {#if scratch && !kept}
              <!-- A session started without a project (`SessionPanel.scratchRow`): keep its folder as a project. -->
              <DropdownRow symbol="folder-plus" title={tr("Maak er een project van", "Turn into project")} detail={tr("Deze sessie begon zonder project. Bewaar de map als project en hij staat bij je favorieten.", "This session started without a project. Keep its folder as a project and it shows in your favorites.")}
                onclick={() => { close(); keepScratch(); }} />
            {/if}
            {#if scratch && !run.repoRoot}
              <DropdownRow symbol="folder-git" title={tr("Maak er een git-repository van", "Make it a git repository")} onclick={() => { close(); initGit(); }} />
            {/if}
            <DropdownRow symbol="git-branch" title={tr("Vork maken", "Fork")} disabledReason={busy} onclick={() => { close(); fork(); }} />
            <DropdownRow symbol="pencil" title={tr("Wijzig naam", "Rename")} onclick={() => { close(); titleDraft = run.title; renaming = true; }} />
            {#if workspace.isFolderGone(run.id)}
              <DropdownRow symbol="folder-search" title={tr("Map zoeken…", "Locate folder…")} onclick={() => { close(); void locateFolderForRun(run); }} />
            {/if}
            <DropdownRow symbol="sparkles" title={tr("Titel opnieuw genereren", "Regenerate title")} disabledReason={regeneratingTitle ? tr("Bezig…", "Working…") : undefined} onclick={() => { close(); regenerateTitle(); }} />
            {#if snoozedUntil && onwake}
              <DropdownRow symbol="alarm-clock" title={tr("Niet meer sluimeren", "Stop snoozing")} onclick={() => { close(); onwake(); }} />
            {:else if !approvals.length && !question && onsnoozeuntilneeded}
              <DropdownRow symbol="bell" title={tr("Sluimer tot hij me nodig heeft", "Snooze until it needs me")} onclick={() => { close(); onsnoozeuntilneeded(); }} />
            {/if}
            {#if guestShares.isShared(runId)}
              <DropdownRow symbol="user-x" title={tr("Stop met delen", "Stop sharing")} onclick={() => { close(); guestShares.stop(runId); }} />
            {:else if guestShares.canShare && !run.archived}
              <DropdownRow
                symbol="user-plus"
                title={tr("Delen met een gast", "Share with a guest")}
                detail={tr("Kopieert een link waarmee iemand deze sessie 24 uur in een browser kan volgen. Wat die schrijft, wacht op jou.", "Copies a link that lets someone follow this session in a browser for 24 hours. What they write waits for you.")}
                onclick={() => { close(); shareWithGuest(); }}
              />
            {/if}
            {#if run.repoRoot}<DropdownRow symbol="diff" title={tr("Wijzigingen bekijken", "View changes")} onclick={() => { close(); openChanges(); }} />{/if}
            <DropdownRow symbol="external-link" title={tr("Open in editor", "Open in editor")} onclick={() => { close(); workspaceApi.openIn(run.workingDirectory).catch((e) => toast.error(tr("Kon de map niet openen", "Could not open the folder"), e)); }} />
            {#if !run.remote && run.workingDirectory}
              <DropdownRow symbol="terminal" title={tr("Open in terminal", "Open in terminal")} onclick={() => { close(); openFolderInTerminal(run.workingDirectory, (terminalId) => sidePanel.openTool(runId, "terminal", { terminalId })).catch((e) => toast.error(tr("Kon terminal niet openen", "Could not open terminal"), e)); }} />
            {/if}
            <DropdownRow symbol="link" title={tr("Kopieer sessielink", "Copy session link")} onclick={() => { close(); copySessionLink(); }} />
            <DropdownRow symbol="copy" title={tr("Kopieer als Markdown", "Copy as Markdown")} onclick={() => { close(); copyMarkdown(); }} />
            <DropdownRow symbol="download" title={tr("Exporteer…", "Export…")} onclick={() => { close(); exportMarkdown(); }} />
            {#if !run.remote}
              <div class="dd-header">{tr("Projecten", "Projects")}</div>
              <SessionProjectPicker
                primary={run.projectPath}
                extraProjects={run.extraProjects ?? []}
                showPrimary={false}
                onadd={(path) => workspace.act(() => workspaceApi.addExtraProject(run.id, path))}
                onremove={(path) => workspace.act(() => workspaceApi.removeExtraProject(run.id, path))}
                onclose={close}
              />
            {/if}
            {#if connectorSignIns.length > 0}
              <ConnectorSignInGroup runId={run.id} connectors={connectorSignIns} onselect={close} />
            {/if}
            <DropdownRow symbol="archive" title={run.archived ? tr("Haal uit archief", "Unarchive") : tr("Archiveer", "Archive")} disabledReason={busy}
              onclick={() => { close(); workspace.act(() => workspaceApi.archive(runId, !run.archived)); }} />
            <DropdownRow symbol="trash-2" title={tr("Verwijder", "Delete")} tint="var(--coral)" disabledReason={busy} onclick={() => { close(); confirmDelete = true; }} />
          {/snippet}
        </Dropdown>
      {/if}
      <span class="spacer"></span>
      {#if showHeaderContext}
        <ContextBreakdown {run} {events} below canCompact={run.provider === "claude" || run.provider === "codex"} />
      {/if}
      {#if usage && isActive(run.status)}
        <!-- `ResourceUsageBadge`: "34 % · 512 MB" while the agent works; amber past three cores. -->
        <span class="resources" class:hot={usage.cpuPercent > 300} title={tr("CPU en geheugen van de agent en wat hij startte", "CPU and memory of the agent and what it started")}>{usageLabel(usage)}</span>
      {/if}
      {#if run.repoRoot}
        <!-- The branch button (`FolderGitButton`): opens or toggles the Changes tab in this session's side panel. -->
        <button class="branch" class:on={panel.open && panel.active === "changes"} title={tr("Wijzigingen bekijken", "View changes")} onclick={toggleChanges}>
          <Ico name="git-branch" size={12} stroke={2.2} /><span class="bname">{run.branch ?? tr("geen branch", "no branch")}</span>{#if run.changedFiles}<span class="files">{run.changedFiles}</span>{/if}{#if run.lastChangeAt && (!run.reviewedAt || run.reviewedAt < run.lastChangeAt) && run.changedFiles}<span class="dot unread"></span>{/if}<Ico name="chevron-down" size={9} stroke={3} />
        </button>
      {/if}
      <!-- The panel toggles (`SessionToolSwitch` on macOS): terminal and the session's right side panel. -->
      <span class="toggles">
        <button class="head-icon" class:on={panel.open && panel.active === "terminal"} disabled={!run.workingDirectory} title={tr("Terminal in de map van deze sessie", "Terminal in this session's folder")} aria-label={tr("Terminal in de map van deze sessie", "Terminal in this session's folder")} onclick={() => runCode("", null)}><Ico name="panel-bottom" size={16} /></button>
        <button class="head-icon" class:on={panel.open} title={panel.open ? tr("Zijpaneel sluiten", "Close side panel") : tr("Zijpaneel openen", "Open side panel")} aria-label={panel.open ? tr("Zijpaneel sluiten", "Close side panel") : tr("Zijpaneel openen", "Open side panel")}
          onclick={() => sidePanel.toggle(runId)}><Ico name="panel-right" size={16} />{#if unseenOutputs && !(panel.open && panel.active === "outputs")}<span class="dot unread"></span>{/if}</button>
      </span>
    </header>

    <!-- Settings › Sessions › Screen reader announcements (`AgentAnnouncer` on the Mac): a hidden aria-live region. -->
    <SessionAnnouncer sessionId={runId} {events} author={workspace.provider(run.provider)?.name ?? run.provider}
      status={approvals.length ? "approval" : question ? "question" : isActive(run.status) ? "working" : "idle"}
      step={isActive(run.status) ? liveStep(events).tool : null} />

    <div class="workspace-split">
      {#if !(panel.open && sidePanel.maximized)}
        <div class="conversation">
          <Timeline {run} {events} asking={!!question} onrevert={askRevert} onedit={askEdit} canEdit={canEditEvent}
            onretry={() => workspace.act(() => workspaceApi.retry(runId))}
            onimplement={implement} openFile={openFileFromTimeline} onrun={runCode} onfork={forkAt} />

          <div class="thread-column foot">
          {#if approvals.length}
            <ApprovalCard approval={approvals[0]} others={approvals.length - 1} compact />
          {/if}

          {#if editTarget}
            <div class="confirm amber">
              <div class="ctext">
                <strong>{tr("Dit bericht opnieuw schrijven?", "Write this message again?")}</strong>
                <span class:err={!!editError} class:faint={!editError}>
                  {editError ?? (editCanRevertFiles
                    ? tr("Het gesprek gaat terug tot vóór \"{message}\" en het bericht staat weer in het invoerveld. De bestanden kunnen blijven zoals ze nu zijn of mee teruggaan.", "The conversation goes back to before \"{message}\" and the message is back in the composer. The files can stay as they are now or go back too.", { message: oneLine(editTarget.text, 60) })
                    : tr("Het gesprek gaat terug tot vóór \"{message}\" en het bericht staat weer in het invoerveld. De bestanden blijven zoals ze nu zijn.", "The conversation goes back to before \"{message}\" and the message is back in the composer. The files stay as they are now.", { message: oneLine(editTarget.text, 60) }))}
                </span>
              </div>
              <div class="cactions">
                <button class="ghost" onclick={() => (editTarget = null)}>{tr("Annuleer", "Cancel")}</button>
                {#if editCanRevertFiles}
                  <button class="ghost" disabled={!!editError || editWorking} onclick={() => editFromHere(false)}>{tr("Bestanden houden", "Keep file changes")}</button>
                  <button class="primary" disabled={!!editError || editWorking} onclick={() => editFromHere(true)}>{editWorking ? tr("Bezig…", "Restoring…") : tr("Bestanden ook terugzetten", "Revert files too")}</button>
                {:else}
                  <button class="primary" disabled={!!editError || editWorking} onclick={() => editFromHere(false)}>{editWorking ? tr("Bezig…", "Restoring…") : tr("Bewerk vanaf hier", "Edit from here")}</button>
                {/if}
              </div>
            </div>
          {:else if revertTarget}
            <div class="confirm amber">
              <div class="ctext">
                <strong>{tr("Bestanden terugzetten?", "Restore files?")}</strong>
                <span class:err={!!revertError} class:faint={!revertError}>
                  {revertError ?? (revertRollsBackConversation
                    ? tr("De bestanden in deze worktree én het gesprek gaan terug naar hoe ze waren vóór “{message}”. Latere wijzigingen gaan verloren en de agent vergeet de latere berichten.", "The files in this worktree and the conversation go back to how they were before “{message}”. Later changes are lost and the agent forgets the later messages.", { message: oneLine(revertTarget.text, 60) })
                    : tr("De bestanden in deze worktree gaan terug naar hoe ze waren vóór “{message}”. Latere wijzigingen gaan verloren; het gesprek blijft.", "The files in this worktree go back to how they were before “{message}”. Later changes are lost; the conversation stays.", { message: oneLine(revertTarget.text, 60) }))}
                </span>
              </div>
              <div class="cactions">
                <button class="ghost" onclick={() => (revertTarget = null)}>{tr("Annuleer", "Cancel")}</button>
                <button class="primary" disabled={!!revertError || reverting} onclick={revert}>{reverting ? tr("Bezig…", "Restoring…") : tr("Zet terug", "Restore")}</button>
              </div>
            </div>
          {:else if confirmDelete}
            <div class="confirm coral">
              <div class="ctext">
                <strong>{tr("“{title}” verwijderen?", "Delete “{title}”?", { title: run.title })}</strong>
                <span class="faint">{tr("Alleen uit Nook. Je map en bestanden blijven staan.", "Only from Nook. Your folder and files stay where they are.")}</span>
              </div>
              <button class="ghost" onclick={() => (confirmDelete = false)}>{tr("Annuleer", "Cancel")}</button>
              <button class="primary" onclick={remove}>{tr("Verwijder", "Delete")}</button>
            </div>
          {:else if question}
            {#key question.id}<QuestionCard request={question} />{/key}
          {:else}
            <!-- Suggested steps for what the agent just said (`ActionSuggestionBar`, BR-60), above the composer. -->
            <ActionSuggestionBar turn={suggestionTurn} busy={isActive(run.status)} place={{ kind: "agent", name: workspace.provider(run.provider)?.name ?? run.provider, title: run.title }}
              lines={() => events.filter((e) => e.kind === "user" || e.kind === "assistant").slice(-12).map((e) => ({ speaker: e.kind === "user" ? "You" : (workspace.provider(run.provider)?.name ?? run.provider), text: e.text, id: e.id, mine: e.kind === "user" }))} />
            {#if run.goal}
              <GoalStrip runId={run.id} goal={run.goal} />
            {/if}
            {#if run.tasks?.length}
              <!-- The agent's own task list with the step it is on (`TaskChecklistCard`, `RunTasks.progress`). -->
              <TaskChecklist steps={run.tasks} live={isActive(run.status)} phase />
            {/if}
            <ResourceWaitStrip runId={run.id} />
            <SideChatStrip items={sideChats} ondismiss={dismissSideChat} />
            {#if connectorSignIns.length > 0}
              <ConnectorSignInBanner runId={run.id} connectors={connectorSignIns} dismissed={workspace.dismissedConnectorSignIns} />
            {/if}
            {#if scriptApproval}
              <ProjectScriptApprovalStrip request={scriptApproval} />
            {/if}
            <GuestStrip runId={run.id} />
            <RunComposer bind:this={composer} {run} onsidechat={askSideChat} />
          {/if}
          </div>
        </div>
      {/if}

      {#if panel.open}
        <SessionSidePanel {run} {events} onrun={runCode} oninitgit={!run.repoRoot ? initGit : undefined} />
      {/if}
    </div>
  </div>
{/if}

<style>
  .panel { display: flex; flex-direction: column; height: 100%; min-height: 0; }
  .workspace-split { display: flex; flex: 1; min-height: 0; min-width: 0; }
  .conversation { display: flex; flex-direction: column; flex: 1; min-height: 0; min-width: 0; }
  /* 52 px like the window's top row; room on the right for the window's buttons on Windows, and on the left for the
     floating list toggle while the session list is away. */
  .thread-head { display: flex; align-items: center; gap: var(--space-12); min-height: 52px; padding: 0 calc(var(--space-16) + var(--caption-room, 0px)) 0 var(--space-16); font: var(--text-body); flex: none; min-width: 0; }
  :global(.main.list-away) .thread-head { padding-left: calc(var(--space-8) + 28px + var(--space-16)); }
  .crumb { flex: 0 1 auto; min-width: 0; margin: 0; padding: 0; border: 0; background: none; font: var(--text-body); color: var(--text2); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; max-width: 200px; }
  .crumb:hover { background: none; color: var(--paper); }
  .slash { color: var(--text3); }
  .title { font: var(--text-emphasis); color: var(--paper); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; min-width: 0; }
  .title.regenerating { background: linear-gradient(90deg, var(--text3) 0%, var(--paper) 50%, var(--text3) 100%); background-size: 200% 100%; -webkit-background-clip: text; background-clip: text; color: transparent; animation: title-shimmer 1.8s linear infinite; }
  @keyframes title-shimmer { from { background-position: 200% 0; } to { background-position: -200% 0; } }
  @media (prefers-reduced-motion: reduce) { .title.regenerating { animation: none; background: none; color: var(--text2); } }
  .head-chev { display: grid; place-items: center; width: 20px; height: 20px; padding: 0; margin: 0; border: 0; border-radius: var(--radius-chip); background: none; color: var(--text3); }
  .head-chev:hover, .head-chev.lit { color: var(--paper); background: none; }
  .resources { font: var(--text-label); font-variant-numeric: tabular-nums; color: var(--text3); white-space: nowrap; }
  .resources.hot { color: var(--amber); }
  .toggles { display: flex; gap: var(--space-2); flex: none; }
  .head-icon { position: relative; display: grid; place-items: center; width: 28px; height: 28px; padding: 0; margin: 0; flex: none; border: 0; border-radius: var(--radius-control); background: transparent; color: var(--text2); }
  .head-icon:hover:not(:disabled), .head-icon.on { background: var(--smoke); color: var(--paper); }
  .head-icon:disabled { opacity: 0.4; }
  .head-icon .dot { position: absolute; top: 4px; right: 4px; }
  .foot { display: flex; flex-direction: column; gap: var(--space-8); padding-bottom: var(--space-16); flex: none; }
  .title-input { flex: 1; padding: 3px 8px; }
  .spacer { flex: 1; }
  .files { font-family: var(--mono); font-size: 11px; color: var(--text3); }
  .branch { display: inline-flex; align-items: center; gap: var(--space-6); height: 26px; padding: 0 7px; margin: 0; border: 0; border-radius: var(--radius-control); background: none; font: var(--text-label); color: var(--text2); min-width: 0; white-space: nowrap; flex-shrink: 1; }
  .branch:hover, .branch.on { background: var(--smoke); color: var(--paper); }
  .branch > :global(svg:last-child) { opacity: 0.5; }
  .bname { flex: 0 1 150px; min-width: 0; width: 150px; text-align: left; overflow: hidden; text-overflow: ellipsis; }
  .confirm { display: flex; flex-wrap: wrap; gap: var(--space-8); align-items: center; padding: var(--space-12); border-radius: var(--radius-composer); border: 1px solid var(--line2); background: var(--surface); }
  .confirm.amber { border-color: color-mix(in srgb, var(--amber) 35%, var(--line2)); }
  .confirm.coral { border-color: color-mix(in srgb, var(--coral) 35%, var(--line2)); }
  .ctext { flex: 1 1 240px; display: flex; flex-direction: column; gap: 2px; font-size: 12px; }
  .ctext strong { font-size: 13px; }
  .cactions { display: flex; flex-wrap: wrap; gap: var(--space-6); align-items: center; flex: none; }
  .err { color: var(--coral); }
</style>
