// Viewed-file tracking for pull requests (`PullRequestViewedFiles` & `agents.pr.files.hideViewed` on the Mac, AG-148):
// each mark remembers a fingerprint of the file's diff at the moment you marked it, so a later push that modifies the
// file lapses the mark to "changed" while untouched files remain viewed. Stored locally for the 200 most recent PRs.

export interface ViewedFileInput {
  path: string;
  status: string;
  additions: number;
  deletions: number;
  patch: string | null;
  previousPath: string | null;
}

export interface ViewedMark {
  revision: string;
  at: number;
}

export interface ViewedFilesState {
  marks: Record<string, Record<string, ViewedMark>>;
}

export type ViewedStatus = "unviewed" | "viewed" | "changed";

export const VIEWED_STORAGE_KEY = "agents.pr.viewedFiles";
export const HIDE_VIEWED_KEY = "agents.pr.files.hideViewed";
export const VIEWED_PR_LIMIT = 200;

export function emptyViewedFiles(): ViewedFilesState {
  return { marks: {} };
}

export function prViewedKey(repo: string, number: number): string {
  return `${repo.toLowerCase()}#${number}`;
}

/// Deterministic content fingerprint for a PR file so any change in diff or metadata invalidates a prior viewed mark.
export function fileRevision(file: ViewedFileInput): string {
  const patch = file.patch ?? "";
  let hash = 2166136261;
  for (let i = 0; i < patch.length; i++) {
    hash ^= patch.charCodeAt(i);
    hash = Math.imul(hash, 16777619);
  }
  return `${file.status}:${file.additions}:${file.deletions}:${file.previousPath ?? ""}:${patch.length}:${(hash >>> 0).toString(16)}`;
}

export function viewedStatus(state: ViewedFilesState, prKey: string, file: ViewedFileInput): ViewedStatus {
  const mark = state.marks[prKey]?.[file.path];
  if (!mark) return "unviewed";
  return mark.revision === fileRevision(file) ? "viewed" : "changed";
}

export function isFileViewed(state: ViewedFilesState, prKey: string, file: ViewedFileInput): boolean {
  return viewedStatus(state, prKey, file) === "viewed";
}

export function viewedCount(state: ViewedFilesState, prKey: string, files: readonly ViewedFileInput[]): number {
  let count = 0;
  for (const file of files) {
    if (isFileViewed(state, prKey, file)) count++;
  }
  return count;
}

/// The files left visible when "Hide viewed files" is on: unviewed files and files changed since they were viewed,
/// preserving their original order.
export function unviewedFiles<T extends ViewedFileInput>(state: ViewedFilesState, prKey: string, files: readonly T[]): T[] {
  return files.filter((file) => !isFileViewed(state, prKey, file));
}

export function setFileViewed(
  state: ViewedFilesState,
  prKey: string,
  file: ViewedFileInput,
  viewed: boolean,
  now = Date.now(),
): ViewedFilesState {
  const nextMarks: Record<string, Record<string, ViewedMark>> = { ...state.marks };
  const current = { ...(nextMarks[prKey] ?? {}) };
  if (viewed) {
    current[file.path] = { revision: fileRevision(file), at: now };
    nextMarks[prKey] = current;
  } else {
    delete current[file.path];
    if (Object.keys(current).length === 0) {
      delete nextMarks[prKey];
    } else {
      nextMarks[prKey] = current;
    }
  }
  const keys = Object.keys(nextMarks);
  if (keys.length > VIEWED_PR_LIMIT) {
    const newest = (k: string) => Math.max(0, ...Object.values(nextMarks[k]).map((m) => m.at));
    const keep = new Set(keys.sort((a, b) => newest(b) - newest(a)).slice(0, VIEWED_PR_LIMIT));
    for (const k of keys) {
      if (!keep.has(k)) delete nextMarks[k];
    }
  }
  return { marks: nextMarks };
}

export function loadViewedFiles(): ViewedFilesState {
  try {
    const raw = localStorage.getItem(VIEWED_STORAGE_KEY);
    if (!raw) return emptyViewedFiles();
    const parsed = JSON.parse(raw) as Partial<ViewedFilesState> | null;
    if (!parsed || typeof parsed !== "object" || !parsed.marks || typeof parsed.marks !== "object") {
      return emptyViewedFiles();
    }
    return { marks: parsed.marks };
  } catch {
    return emptyViewedFiles();
  }
}

export function saveViewedFiles(state: ViewedFilesState): void {
  try {
    localStorage.setItem(VIEWED_STORAGE_KEY, JSON.stringify(state));
  } catch {
    // Storage full or unavailable.
  }
}

export function loadHideViewed(): boolean {
  try {
    return localStorage.getItem(HIDE_VIEWED_KEY) === "1";
  } catch {
    return false;
  }
}

export function saveHideViewed(hide: boolean): void {
  try {
    localStorage.setItem(HIDE_VIEWED_KEY, hide ? "1" : "0");
  } catch {
    // Storage full or unavailable.
  }
}
