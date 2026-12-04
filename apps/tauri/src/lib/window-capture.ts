// Pure routing helpers for front-window capture (`AppModel.captureSession` on the Mac, SV-70).

export interface CaptureCandidateRun {
  id: string;
  title: string;
  archived: boolean;
  updatedAt: string;
}

/**
 * Picks the agent session a window capture goes to: the currently selected non-archived run, else the most recently
 * updated non-archived run, else `null` (caller falls back to the Nook chat).
 */
export function pickCaptureSession<T extends CaptureCandidateRun>(
  selectedId: string | null | undefined,
  runs: readonly T[],
): T | null {
  const active = runs.filter((r) => !r.archived);
  if (!active.length) return null;
  if (selectedId && selectedId.startsWith("run:")) {
    const wanted = selectedId.slice(4);
    const chosen = active.find((r) => r.id === wanted);
    if (chosen) return chosen;
  }
  return active.reduce((latest, run) => (run.updatedAt > latest.updatedAt ? run : latest), active[0]);
}
