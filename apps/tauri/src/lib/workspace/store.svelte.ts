// De staat van de werkruimte in de interface (Svelte 5 runes). De waarheid staat in Rust; dit volgt de events.
import {
  workspaceApi,
  workspaceEvents,
  type ConnectorSignIn,
  type MessageQueue,
  type ProjectScriptRequest,
  type RunEvent,
  type WorkspaceOverview,
  type WorkspaceRun,
  type WorktreeSetupProgress,
} from "./api";

class WorkspaceStore {
  overview = $state<WorkspaceOverview | null>(null);
  /// Tijdlijnen en wachtrijen van sessies die open staan.
  timelines = $state<Record<string, RunEvent[]>>({});
  queues = $state<Record<string, MessageQueue>>({});
  /// Sessions whose title is currently being regenerated (`WorkspaceManager.regeneratingTitles` on macOS).
  regeneratingTitles = $state<string[]>([]);
  error = $state<string | null>(null);
  private started = false;
  private refreshing: Promise<void> | null = null;
  private loading = new Set<string>();

  runs = $derived(this.overview?.runs ?? []);
  providers = $derived(this.overview?.providers ?? []);
  settings = $derived(this.overview?.settings ?? null);
  dismissedConnectorSignIns = $derived(this.overview?.settings?.dismissedConnectorSignIns ?? []);
  scriptApprovals = $derived<ProjectScriptRequest[]>(this.overview?.scriptApprovals ?? []);

  async start() {
    if (this.started) return;
    this.started = true;
    await this.refresh();
    workspaceEvents.onChanged(() => {
      this.refresh();
      for (const id of Object.keys(this.queues)) this.loadQueue(id);
    });
    workspaceEvents.onTimeline((id) => {
      if (id in this.timelines) this.loadTimeline(id);
    });
  }

  /// A burst of events becomes one fetch. An event during a fetch asks for one more afterwards, because the fetch that
  /// is running may have read the state before that change.
  private again = false;

  async refresh(): Promise<void> {
    if (this.refreshing) {
      this.again = true;
      return this.refreshing;
    }
    this.refreshing = (async () => {
      try {
        this.overview = await workspaceApi.overview();
      } catch (e) {
        this.error = String(e);
      } finally {
        this.refreshing = null;
        if (this.again) {
          this.again = false;
          void this.refresh();
        }
      }
    })();
    return this.refreshing;
  }

  run(id: string): WorkspaceRun | undefined {
    const key = id.replace(/^run:/, "");
    return this.runs.find((r) => r.id === key);
  }

  worktreeSetup(id: string): WorktreeSetupProgress | undefined {
    const key = id.replace(/^run:/, "");
    return this.overview?.worktreeSetups?.[key];
  }

  connectorSignIns(id: string): ConnectorSignIn[] {
    const key = id.replace(/^run:/, "");
    return this.overview?.connectorSignIns?.[key] ?? [];
  }

  scriptApprovalForRun(id: string): ProjectScriptRequest | undefined {
    const key = id.replace(/^run:/, "");
    return this.scriptApprovals.find((r) => r.runId === key);
  }

  isRunning(id: string): boolean {
    return this.overview?.running.includes(id.replace(/^run:/, "")) ?? false;
  }

  /** True when this local, non-worktree session's folder no longer exists on disk (`folderGone`, AG-145). */
  isFolderGone(id: string): boolean {
    return this.overview?.folderGone?.includes(id.replace(/^run:/, "")) ?? false;
  }

  provider(p: string) {
    return this.providers.find((x) => x.provider === p);
  }

  /// Een stroom events wordt één keer ophalen; komt er tijdens het laden iets bij, dan nog één keer.
  async loadTimeline(id: string) {
    const key = id.replace(/^run:/, "");
    if (this.loading.has(key)) {
      this.loading.add(key + ":again");
      return;
    }
    this.loading.add(key);
    try {
      this.timelines[key] = await workspaceApi.timeline(key);
    } catch (e) {
      this.error = String(e);
    } finally {
      this.loading.delete(key);
      if (this.loading.delete(key + ":again")) this.loadTimeline(key);
    }
  }

  async loadQueue(id: string) {
    const key = id.replace(/^run:/, "");
    try {
      this.queues[key] = await workspaceApi.queue(key);
    } catch {
      delete this.queues[key];
    }
  }

  isRegeneratingTitle(id: string): boolean {
    return this.regeneratingTitles.includes(id.replace(/^run:/, ""));
  }

  /// Regenerates a session's title and keeps it marked in `regeneratingTitles` until done so header & list shimmer.
  async regenerateTitle(id: string): Promise<string> {
    const key = id.replace(/^run:/, "");
    if (!this.regeneratingTitles.includes(key)) {
      this.regeneratingTitles = [...this.regeneratingTitles, key];
    }
    try {
      const { invoke } = await import("@tauri-apps/api/core");
      const title = await invoke<string>("workspace_regenerate_title", { run: key });
      await this.refresh();
      return title;
    } finally {
      this.regeneratingTitles = this.regeneratingTitles.filter((x) => x !== key);
    }
  }

  /// Voert een actie uit en laat een fout zien in plaats van hem in te slikken.
  async act<T>(f: () => Promise<T>): Promise<T | undefined> {
    this.error = null;
    try {
      return await f();
    } catch (e) {
      this.error = String(e);
      return undefined;
    } finally {
      this.refresh();
    }
  }
}

export const workspace = new WorkspaceStore();
