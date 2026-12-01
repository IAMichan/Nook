// The mark a pull request wears, as the Mac's `PullRequestItem.stateGlyph`: merged and closed as they are, an open one
// that conflicts with its base the conflict mark, a draft the draft mark, else open.
import type { PullMark } from "./pull-request-marks";

export function pullMark(p: { state: string; draft?: boolean; conflicting?: boolean; conflict?: boolean }): PullMark {
  if (p.state === "merged") return "merged";
  if (p.state === "closed") return "closed";
  if (p.conflicting || p.conflict) return "conflict";
  return p.draft || p.state === "draft" ? "draft" : "open";
}
