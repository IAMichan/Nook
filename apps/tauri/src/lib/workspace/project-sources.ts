// Pure helpers for multi-project session labels (`SessionProjects`, #1549) and project source parsing
// (`AddProjectSource`, #1482) — part of AG-113.

/** Turns a browser page URL (`https://github.com/owner/repo/pull/12`) into its repository clone URL. */
export function repositoryUrlFromPage(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  if (trimmed.startsWith("git@") || trimmed.startsWith("ssh://")) return trimmed;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return trimmed;
    const host = parsed.hostname.toLowerCase();
    const segs = parsed.pathname.split("/").filter(Boolean);
    if (segs.length >= 2) {
      // GitHub / Bitbucket / Gitea / Forgejo: owner/repo[/pull/N|tree/...]
      if (
        host === "github.com" ||
        host.endsWith(".github.com") ||
        host === "bitbucket.org" ||
        host === "codeberg.org"
      ) {
        const repo = segs[1].replace(/\.git$/i, "");
        return `${parsed.origin}/${segs[0]}/${repo}.git`;
      }
      // GitLab: group[/sub]/repo/-/...
      const dashIdx = segs.indexOf("-");
      if (host === "gitlab.com" || host.includes("gitlab")) {
        const repoSegs = dashIdx >= 2 ? segs.slice(0, dashIdx) : segs;
        const last = repoSegs[repoSegs.length - 1].replace(/\.git$/i, "");
        return `${parsed.origin}/${[...repoSegs.slice(0, -1), last].join("/")}.git`;
      }
    }
    return trimmed;
  } catch {
    return trimmed;
  }
}

/** Parses `"owner/repo"`, `"github.com/owner/repo"`, or a GitHub URL into `"https://github.com/owner/repo.git"`. */
export function githubCloneUrl(typed: string): string | null {
  let text = typed.trim();
  if (!text) return null;
  if (text.startsWith("https://") || text.startsWith("git@")) {
    const url = repositoryUrlFromPage(text);
    return /^(https:\/\/(www\.)?github\.com\/|git@github\.com:)/i.test(url) ? url : null;
  }
  for (const prefix of ["http://", "www.", "github.com/"]) {
    if (text.toLowerCase().startsWith(prefix)) {
      text = text.slice(prefix.length);
    }
  }
  if (text.endsWith(".git")) text = text.slice(0, -4);
  text = text.replace(/\/+$/, "");
  const parts = text.split("/");
  if (parts.length !== 2) return null;
  const ok = (p: string) => p.length > 0 && !p.startsWith(".") && /^[A-Za-z0-9._-]+$/.test(p);
  if (!parts.every(ok)) return null;
  return `https://github.com/${parts[0]}/${parts[1]}.git`;
}

/** True when `url` looks like a clonable Git URL (`https://`, `http://`, `ssh://`, or `git@host:owner/repo`). */
export function isValidCloneUrl(url: string): boolean {
  const t = url.trim();
  if (!t || /\s/.test(t)) return false;
  if (/^git@[^:\s]+:[^/\s][^:\s]*$/.test(t)) return true;
  try {
    const u = new URL(t);
    if (!["https:", "http:", "ssh:"].includes(u.protocol)) return false;
    const segs = u.pathname.split("/").filter(Boolean);
    return !!u.hostname && segs.length >= 2;
  } catch {
    return false;
  }
}

/** Cleans a typed project name into a safe single folder name (matching macOS `AddProjectPalette.name`). */
export function sanitizeProjectName(typed: string): string {
  return typed
    .trim()
    .replace(/[/\\:]/g, "-")
    .replace(/^\.+|\.+$/g, "")
    .trim();
}

function leafName(path: string): string {
  const cleaned = path.replace(/[\\/]+$/, "");
  const idx = Math.max(cleaned.lastIndexOf("/"), cleaned.lastIndexOf("\\"));
  return idx >= 0 ? cleaned.slice(idx + 1) : cleaned;
}

/** Deduplicated names of additional projects a session touched, excluding the session's own project name. */
export function multiProjectNames(otherPaths: string[] | undefined, ownName: string): string[] {
  if (!otherPaths?.length) return [];
  const seen = new Set<string>([ownName]);
  const out: string[] = [];
  for (const p of otherPaths) {
    const name = leafName(p).trim();
    if (name && !seen.has(name)) {
      seen.add(name);
      out.push(name);
    }
  }
  return out;
}

/** Formats `"Nook + monorepo"` or `"Nook + monorepo +2"` (`SessionProjects.label` on macOS, #1549). */
export function multiProjectLabel(ownName: string, otherPaths: string[] | undefined, shown = 1): string {
  const others = multiProjectNames(otherPaths, ownName);
  if (!others.length || shown <= 0) return ownName;
  const named = others.slice(0, shown).join(" + ");
  const rest = others.length - shown;
  return rest > 0 ? `${ownName} + ${named} +${rest}` : `${ownName} + ${named}`;
}

/** At most this many extra projects can be attached to a single session (`SessionProjects.limit`, AG-144). */
export const MAX_EXTRA_PROJECTS = 6;

/** Trims trailing path separators so equivalent paths compare equal. */
export function cleanProjectPath(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  if (trimmed === "/" || trimmed === "\\" || /^[A-Za-z]:[\\/]$/.test(trimmed)) return trimmed;
  return trimmed.replace(/[\\/]+$/, "");
}

/** Case-normalizing path comparison suitable for Windows & POSIX project paths. */
export function sameProjectPath(a: string, b: string): boolean {
  const lhs = cleanProjectPath(a).replace(/\\/g, "/");
  const rhs = cleanProjectPath(b).replace(/\\/g, "/");
  if (!lhs || !rhs) return false;
  if (/^[A-Za-z]:\//.test(lhs) || /^[A-Za-z]:\//.test(rhs)) {
    return lhs.toLowerCase() === rhs.toLowerCase();
  }
  return lhs === rhs;
}

/** Combines explicitly attached `extraProjects` with auto-detected `otherProjects` without duplicates. */
export function allOtherProjects(extraProjects: string[] | undefined, otherProjects: string[] | undefined): string[] {
  const out: string[] = [];
  const push = (path: string) => {
    const clean = cleanProjectPath(path);
    if (!clean) return;
    if (!out.some((existing) => sameProjectPath(existing, clean))) out.push(clean);
  };
  for (const p of extraProjects ?? []) push(p);
  for (const p of otherProjects ?? []) push(p);
  return out;
}

/** Compact label for the mid-session projects pill: empty when none, else `"+ api"` or `"+ api +2"`. */
export function projectSummaryLabel(extraProjects: string[] | undefined, nameOf: (path: string) => string = leafName): string {
  if (!extraProjects?.length) return "";
  const first = nameOf(extraProjects[0]).trim() || leafName(extraProjects[0]);
  const rest = extraProjects.length - 1;
  return rest > 0 ? `+ ${first} +${rest}` : `+ ${first}`;
}

/** Multi-line tooltip listing primary path followed by any extra project paths. */
export function projectTooltip(primary: string, extraProjects: string[] | undefined): string {
  const list = [primary, ...(extraProjects ?? [])].map(cleanProjectPath).filter(Boolean);
  return list.join("\n");
}

/** Adds `path` to an unsaved list of extra projects (pre-start composer), enforcing dedupe, primary exclusion, and limit. */
export function addExtraProjectLocal(path: string, primary: string, current: string[]): string[] {
  if (current.length >= MAX_EXTRA_PROJECTS) return current;
  const clean = cleanProjectPath(path);
  if (!clean || clean === "/" || clean === "\\" || /^[A-Za-z]:[\\/]$/.test(clean)) return current;
  if (primary && sameProjectPath(clean, primary)) return current;
  if (current.some((p) => sameProjectPath(p, clean))) return current;
  return [...current, clean];
}

/** Removes `path` from an unsaved list of extra projects (pre-start composer). */
export function removeExtraProjectLocal(path: string, current: string[]): string[] {
  const clean = cleanProjectPath(path);
  if (!clean) return current;
  return current.filter((p) => !sameProjectPath(p, clean));
}
