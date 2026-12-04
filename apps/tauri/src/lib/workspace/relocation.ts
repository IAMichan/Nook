// Pure helpers for moving a session to another project and "Locate folder…" (AG-145).
// Mirrors `SessionRelocation.swift` and `WorkspaceManager+Relocation.swift` on macOS.
import { projectName, type WorkspaceRun, type WorkspaceSettings } from "./api";

/** Trims whitespace and trailing path separators (`/` or `\`), keeping a root `/` intact. */
export function trimPath(path: string): string {
  const clean = path.trim();
  return clean.length > 1 ? clean.replace(/[\\/]+$/, "") : clean;
}

function isInside(path: string, root: string): boolean {
  if (!path.startsWith(root) || path.length <= root.length) return false;
  const ch = path[root.length];
  return ch === "/" || ch === "\\";
}

/**
 * The folder "Locate folder…" asks for when a session's folder is gone: its project, when it works
 * in its project's folder or below it (the whole project moved), else the folder it works in.
 */
export function missingRoot(run: Pick<WorkspaceRun, "projectPath" | "workingDirectory">): string {
  const project = trimPath(run.projectPath);
  const folder = trimPath(run.workingDirectory);
  if (project && (folder === project || isInside(folder, project))) return project;
  return folder;
}

/** Parent folder to open the folder picker beside a renamed or moved folder. */
export function parentFolder(path: string): string | undefined {
  const clean = trimPath(path);
  if (!clean) return undefined;
  const idx = Math.max(clean.lastIndexOf("/"), clean.lastIndexOf("\\"));
  if (idx < 0) return undefined;
  if (idx === 0) return "/";
  // Preserve Windows drive root like `C:\`
  if (idx === 2 && clean[1] === ":") return clean.slice(0, 3);
  return clean.slice(0, idx);
}

/**
 * Projects a local session can move to: favorites, recent projects, and projects with overrides,
 * deduplicated in order, without the session's current project and without archived projects.
 */
export function moveTargets(
  settings: WorkspaceSettings | null | undefined,
  run: Pick<WorkspaceRun, "projectPath" | "remote">,
): string[] {
  if (!settings || run.remote) return [];
  const here = trimPath(run.projectPath);
  const overrides = settings.projectOverrides ?? {};
  const known = [
    ...(settings.favoriteProjects ?? []),
    ...(settings.recentProjects ?? []),
    ...Object.keys(overrides).sort(),
  ];
  const out: string[] = [];
  for (const raw of known) {
    const clean = trimPath(raw);
    if (!clean || clean === here || out.includes(clean)) continue;
    if (overrides[clean]?.archived) continue;
    out.push(clean);
  }
  return out;
}

/** Project's custom display name from Settings › Projects, falling back to its folder name. */
export function projectDisplayName(settings: WorkspaceSettings | null | undefined, path: string): string {
  const clean = trimPath(path);
  const custom = settings?.projectOverrides?.[clean]?.name?.trim();
  return custom || projectName(clean);
}
