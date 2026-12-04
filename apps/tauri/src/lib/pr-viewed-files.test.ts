import { describe, expect, it } from "vitest";
import {
  VIEWED_PR_LIMIT,
  emptyViewedFiles,
  isFileViewed,
  prViewedKey,
  setFileViewed,
  unviewedFiles,
  viewedCount,
  viewedStatus,
  type ViewedFileInput,
} from "./pr-viewed-files";

const makeFile = (path: string, patch = "@@ -1 +1 @@\n-a\n+b"): ViewedFileInput => ({
  path,
  status: "modified",
  additions: 1,
  deletions: 1,
  patch,
  previousPath: null,
});

describe("pr-viewed-files (PullRequestViewedFiles, AG-148)", () => {
  it("tracks viewed marks per PR key and counts viewed files", () => {
    const key = prViewedKey("IAMichan/Nook", 42);
    expect(key).toBe("iamichan/nook#42");

    const a = makeFile("src/a.ts");
    const b = makeFile("src/b.ts");
    const c = makeFile("src/c.ts");
    const files = [a, b, c];

    let state = emptyViewedFiles();
    expect(viewedCount(state, key, files)).toBe(0);
    expect(unviewedFiles(state, key, files)).toEqual([a, b, c]);

    state = setFileViewed(state, key, a, true, 1000);
    state = setFileViewed(state, key, c, true, 2000);
    expect(isFileViewed(state, key, a)).toBe(true);
    expect(isFileViewed(state, key, b)).toBe(false);
    expect(viewedCount(state, key, files)).toBe(2);
    expect(unviewedFiles(state, key, files)).toEqual([b]);

    state = setFileViewed(state, key, a, false, 3000);
    expect(viewedStatus(state, key, a)).toBe("unviewed");
    expect(unviewedFiles(state, key, files)).toEqual([a, b]);
  });

  it("lapses a viewed mark to changed when a file's diff changes and keeps it visible", () => {
    const key = prViewedKey("owner/repo", 7);
    const v1 = makeFile("src/app.ts", "@@ -1 +1 @@\n-old\n+new");
    const v2 = makeFile("src/app.ts", "@@ -1 +1 @@\n-old\n+newer");
    const untouched = makeFile("src/keep.ts");

    let state = setFileViewed(emptyViewedFiles(), key, v1, true, 1000);
    state = setFileViewed(state, key, untouched, true, 1000);

    expect(viewedStatus(state, key, v2)).toBe("changed");
    expect(isFileViewed(state, key, v2)).toBe(false);
    expect(viewedCount(state, key, [v2, untouched])).toBe(1);
    // "Hide viewed files" leaves changed files visible so the reviewer sees what changed.
    expect(unviewedFiles(state, key, [v2, untouched])).toEqual([v2]);
  });

  it("caps stored PR entries at VIEWED_PR_LIMIT keeping the most recent", () => {
    let state = emptyViewedFiles();
    const file = makeFile("README.md");
    for (let i = 0; i < VIEWED_PR_LIMIT + 15; i++) {
      state = setFileViewed(state, prViewedKey("org/repo", i), file, true, i * 10);
    }
    expect(Object.keys(state.marks).length).toBe(VIEWED_PR_LIMIT);
    expect(state.marks[prViewedKey("org/repo", 0)]).toBeUndefined();
    expect(state.marks[prViewedKey("org/repo", VIEWED_PR_LIMIT + 14)]).toBeDefined();
  });
});
