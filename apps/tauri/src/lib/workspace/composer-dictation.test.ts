import { describe, expect, it } from "vitest";
import {
  barLevels,
  beginDictation,
  discardDictation,
  finishDictation,
  idleDictation,
  insertSpoken,
  isDictationActive,
  joinSpoken,
  landDictation,
  previewDictation,
  requestDictationSend,
} from "./composer-dictation";

describe("composer-dictation (AG-91)", () => {
  it("joins spoken words cleanly after typed text", () => {
    expect(joinSpoken("a ", "b")).toBe("a b");
    expect(joinSpoken("a\n", "b")).toBe("a\nb");
    expect(joinSpoken("a", "  ")).toBe("a");
    expect(joinSpoken("", " b ")).toBe("b");
    expect(joinSpoken("hello", "world")).toBe("hello world");
  });

  it("inserts spoken words at caret or selection with smart spacing", () => {
    expect(insertSpoken("there", "hi.", 2, 2)).toEqual({ text: "hi there.", caret: 8 });
    expect(insertSpoken("new", "fix old bug", 4, 7)).toEqual({ text: "fix new bug", caret: 7 });
    expect(insertSpoken("first", "second", 0, 0)).toEqual({ text: "first second", caret: 5 });
    expect(insertSpoken("   ", "keep me", 4, 4)).toEqual({ text: "keep me", caret: 4 });
  });

  it("runs the full listen -> finish -> land lifecycle", () => {
    let s = idleDictation();
    expect(isDictationActive(s)).toBe(false);

    const begun = beginDictation(s, "Check", 5, 5);
    expect(begun.started).toBe(true);
    s = begun.state;
    expect(isDictationActive(s)).toBe(true);
    expect(beginDictation(s, "other").started).toBe(false);

    expect(previewDictation(s, "the tests")).toEqual({ text: "Check the tests", caret: 15 });

    const fin = finishDictation(s);
    expect(fin.shouldStopMic).toBe(true);
    s = fin.state;
    expect(s.phase).toBe("finishing");
    expect(finishDictation(s).shouldStopMic).toBe(false);

    const landed = landDictation(s, "the tests now");
    expect(landed.text).toBe("Check the tests now");
    expect(landed.caret).toBe(19);
    expect(landed.send).toBe(false);
    expect(isDictationActive(landed.state)).toBe(false);
  });

  it("handles send-while-dictating and discard", () => {
    let s = beginDictation(idleDictation(), "Draft").state;
    const req = requestDictationSend(s);
    expect(req.shouldStopMic).toBe(true);
    expect(req.state.sendsWhenDone).toBe(true);
    expect(req.state.phase).toBe("finishing");

    const landed = landDictation(req.state, "spoken");
    expect(landed.text).toBe("Draft spoken");
    expect(landed.send).toBe(true);

    const s2 = beginDictation(idleDictation(), "Before").state;
    const s2Send = requestDictationSend(s2).state;
    const discarded = discardDictation(s2Send);
    expect(discarded.before).toBe("Before");
    expect(isDictationActive(discarded.state)).toBe(false);
    expect(discardDictation(discarded.state).before).toBeNull();
  });

  it("produces 12 bounded level bars", () => {
    const quiet = barLevels(0);
    const loud = barLevels(1);
    expect(quiet).toHaveLength(12);
    expect(quiet.every((v) => Math.abs(v - 0.2) < 1e-9)).toBe(true);
    expect(loud.every((v) => v >= 0.2 && v <= 1)).toBe(true);
  });
});
