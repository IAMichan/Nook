import { describe, expect, it } from "vitest";
import {
  acceptComposerGhost,
  canShowMirrorGhost,
  carryComposerGhost,
  shouldAskComposerCompletion,
} from "./composer-ghost";

describe("composer-ghost (#1522 / AG-91)", () => {
  const base = {
    before: "Please refactor the ",
    after: "",
    isDictating: false,
    isEditing: false,
    isPopupOpen: false,
    hasInlineName: false,
  };

  it("gates completion requests on caret position, lists, and composer modes", () => {
    expect(shouldAskComposerCompletion(base)).toBe(true);
    expect(shouldAskComposerCompletion({ ...base, after: "   \nsecond line" })).toBe(true);
    expect(shouldAskComposerCompletion({ ...base, after: "remaining" })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "   " })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "line one\n" })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "/plan" })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "check @file" })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "check #12" })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "use $skill" })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, before: "check @file " })).toBe(true);
    expect(shouldAskComposerCompletion({ ...base, isDictating: true })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, isEditing: true })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, isPopupOpen: true })).toBe(false);
    expect(shouldAskComposerCompletion({ ...base, hasInlineName: true })).toBe(false);
  });

  it("checks whether mirror ghost fits without colliding with following text", () => {
    expect(canShowMirrorGhost("")).toBe(true);
    expect(canShowMirrorGhost("  \nnext line")).toBe(true);
    expect(canShowMirrorGhost(" later")).toBe(false);
  });

  it("carries ghost text smoothly when the user types through it", () => {
    expect(carryComposerGhost("Fix ", 4, "Fix t", 5, "the bug now")).toBe("he bug now");
    expect(carryComposerGhost("Fix \nend", 4, "Fix t\nend", 5, "the bug")).toBe("he bug");
    expect(carryComposerGhost("Fix ", 4, "Fix x", 5, "the bug")).toBe("");
    expect(carryComposerGhost("Fix t", 5, "Fix ", 4, "he bug")).toBe("");
    expect(carryComposerGhost("Fix ", 4, "Fix it", 6, "it")).toBe("");
  });

  it("accepts next word with Tab and full suffix with Shift+Tab", () => {
    const word = acceptComposerGhost("Fix ", 4, "the bug, please", false, true, true);
    expect(word.text).toBe("Fix the ");
    expect(word.caret).toBe(8);
    expect(word.remaining).toBe("bug, please");
    expect(word.consumedAll).toBe(false);

    const all = acceptComposerGhost(word.text, word.caret, word.remaining, true, true, true);
    expect(all.text).toBe("Fix the bug, please");
    expect(all.caret).toBe("Fix the bug, please".length);
    expect(all.remaining).toBe("");
    expect(all.consumedAll).toBe(true);
  });
});
