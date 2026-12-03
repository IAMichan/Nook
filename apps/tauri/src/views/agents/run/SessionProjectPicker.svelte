<script lang="ts">
  // Reusable picker for attaching and detaching multiple projects on a session (`SessionProjectPickerContent` on macOS, AG-144).
  // Renders inside a `<Dropdown>`: optional primary row, currently attached projects with remove action, favorites &
  // recent projects, and a multi-folder system picker.
  import { open as openDialog } from "@tauri-apps/plugin-dialog";
  import Ico from "../../../components/ui/Ico.svelte";
  import DropdownRow from "../../../components/ui/DropdownRow.svelte";
  import { tr } from "../../../lib/i18n.svelte";
  import { agents } from "../../../lib/agents.svelte";
  import { workspace } from "../../../lib/workspace/store.svelte";
  import { isScratch, projectName, type ProjectOverride } from "../../../lib/workspace/api";
  import { cleanProjectPath, MAX_EXTRA_PROJECTS, sameProjectPath } from "../../../lib/workspace/project-sources";

  let {
    primary,
    extraProjects,
    showPrimary = true,
    onadd,
    onremove,
    onclose,
  }: {
    primary: string;
    extraProjects: string[];
    showPrimary?: boolean;
    onadd: (path: string) => void;
    onremove: (path: string) => void;
    onclose?: () => void;
  } = $props();

  const settings = $derived(workspace.settings);
  const overrides = $derived(
    (settings as unknown as { projectOverrides?: Record<string, ProjectOverride> } | null)?.projectOverrides ?? {},
  );
  const displayName = (path: string) => overrides[cleanProjectPath(path)]?.name?.trim() || projectName(path);
  const isArchived = (path: string) => !!overrides[cleanProjectPath(path)]?.archived;
  const isExcluded = (path: string) =>
    (!!primary && sameProjectPath(path, primary)) || extraProjects.some((p) => sameProjectPath(p, path));

  const favorites = $derived.by(() => {
    const out: string[] = [];
    for (const raw of settings?.favoriteProjects ?? []) {
      const path = cleanProjectPath(raw);
      if (!path || isScratch(path) || isArchived(path) || isExcluded(path)) continue;
      if (!out.some((p) => sameProjectPath(p, path))) out.push(path);
    }
    return out;
  });

  const recent = $derived.by(() => {
    const out: string[] = [];
    const pool = [
      settings?.lastProject ?? "",
      ...(settings?.recentProjects ?? []),
      ...(agents.history?.sessions ?? []).map((s) => s.cwd),
    ];
    for (const raw of pool) {
      const path = cleanProjectPath(raw);
      if (!path || isScratch(path) || isArchived(path) || isExcluded(path)) continue;
      if (favorites.some((p) => sameProjectPath(p, path))) continue;
      if (!out.some((p) => sameProjectPath(p, path))) out.push(path);
      if (out.length >= 10) break;
    }
    return out;
  });

  const atLimit = $derived(extraProjects.length >= MAX_EXTRA_PROJECTS);
  const limitReason = $derived(
    atLimit
      ? tr("Maximaal {n} extra projecten per sessie", "Up to {n} extra projects per session", { n: MAX_EXTRA_PROJECTS })
      : undefined,
  );

  async function chooseFolders() {
    if (atLimit) return;
    onclose?.();
    try {
      const picked = await openDialog({
        directory: true,
        multiple: true,
        title: tr("Kies mappen om aan deze sessie toe te voegen", "Choose folders to add to this session"),
        defaultPath: primary || undefined,
      });
      const list = Array.isArray(picked) ? picked : picked ? [picked] : [];
      for (const path of list) {
        if (typeof path === "string" && path.trim()) onadd(path);
      }
    } catch {
      // Dialog dismissed or unavailable.
    }
  }
</script>

{#if showPrimary && primary}
  <div class="dd-header">{tr("Hoofdproject", "Primary")}</div>
  <div class="sp-primary" title={primary}>
    <Ico name="folder" size={14} />
    <span class="sp-meta">
      <span class="sp-name">{displayName(primary)}</span>
      <span class="sp-path">{primary}</span>
    </span>
    <span class="sp-badge">{tr("Hoofdproject", "Primary")}</span>
  </div>
{/if}

{#if extraProjects.length}
  <div class="dd-header">{tr("Toegevoegde projecten", "Added projects")}</div>
  {#each extraProjects as path (path)}
    <div class="sp-attached" title={path}>
      <Ico name="folder" size={14} />
      <span class="sp-meta">
        <span class="sp-name">{displayName(path)}</span>
        <span class="sp-path">{path}</span>
      </span>
      <button
        type="button"
        class="sp-remove"
        title={tr("{name} uit sessie verwijderen", "Remove {name} from session", { name: displayName(path) })}
        aria-label={tr("{name} uit sessie verwijderen", "Remove {name} from session", { name: displayName(path) })}
        onclick={() => onremove(path)}
      >
        <Ico name="x" size={12} stroke={2.4} />
      </button>
    </div>
  {/each}
{/if}

{#if favorites.length}
  <div class="dd-header">{tr("Favorieten", "Favorites")}</div>
  {#each favorites as path (path)}
    <DropdownRow
      symbol="folder"
      title={displayName(path)}
      detail={path}
      disabledReason={limitReason}
      onclick={() => onadd(path)}
    />
  {/each}
{/if}

{#if recent.length}
  <div class="dd-header">{tr("Recent", "Recent")}</div>
  {#each recent as path (path)}
    <DropdownRow
      symbol="folder"
      title={displayName(path)}
      detail={path}
      disabledReason={limitReason}
      onclick={() => onadd(path)}
    />
  {/each}
{/if}

<DropdownRow
  symbol="folder-plus"
  title={tr("Kies map…", "Choose folder…")}
  disabledReason={limitReason}
  onclick={chooseFolders}
/>

<style>
  .sp-primary,
  .sp-attached {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    padding: var(--space-6) var(--space-8);
    border-radius: var(--radius-chip);
    color: var(--text2);
  }
  .sp-attached:hover {
    background: var(--smoke);
  }
  .sp-meta {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
  }
  .sp-name {
    font: var(--text-control);
    color: var(--paper);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .sp-path {
    font: var(--text-detail);
    color: var(--text3);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .sp-badge {
    flex: none;
    padding: var(--space-2) var(--space-6);
    border-radius: var(--radius-chip);
    background: var(--smoke);
    color: var(--text2);
    font: var(--text-label);
  }
  .sp-remove {
    flex: none;
    display: grid;
    place-items: center;
    width: 22px;
    height: 22px;
    margin: 0;
    padding: 0;
    border: 0;
    border-radius: var(--radius-chip);
    background: transparent;
    color: var(--text3);
  }
  .sp-remove:hover {
    background: var(--graphite);
    color: var(--paper);
  }
</style>
