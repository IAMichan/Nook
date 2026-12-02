import { describe, expect, it } from "vitest";
import {
  buildSteps,
  clampRange,
  familyWeight,
  modelStarts,
  nearestThumb,
  sortEfforts,
  stepIndex,
  stepMeters,
  tierOf,
  tierRanges,
  tierStarts,
  versionNumber,
  type ThinkingModel,
} from "./thinking-power";

const m = (id: string, name: string, efforts: string[] = [], extra: Partial<ThinkingModel> = {}): ThinkingModel => ({ id, name, efforts, ...extra });

describe("thinking power", () => {
  it("puts a model in a band by the words of its id and name", () => {
    expect(tierOf("claude-haiku-5-5", "Claude Haiku 5.5")).toBe("light");
    expect(tierOf("gpt-5.5-mini", "GPT-5.5 mini")).toBe("light");
    expect(tierOf("gemini-3-flash", "Gemini 3 Flash")).toBe("light");
    expect(tierOf("claude-opus-5", "Claude Opus 5")).toBe("strong");
    expect(tierOf("gpt-5.5-pro", "GPT-5.5 Pro")).toBe("strong");
    expect(tierOf("claude-sonnet-5-5", "Claude Sonnet 5.5")).toBe("standard");
    // Words, not substrings: "promise" is no "pro", "minimum" no "mini".
    expect(tierOf("promise-minimum", "Promise")).toBe("standard");
  });

  it("weighs families lightest first, first match wins", () => {
    expect(familyWeight("gemini-flash-lite", "")).toBe(10);
    expect(familyWeight("gpt-mini", "")).toBe(20);
    expect(familyWeight("codex-spark", "")).toBe(20);
    expect(familyWeight("flash", "")).toBe(30);
    // Whole words: "gemini" is no "mini".
    expect(familyWeight("gemini-3-flash", "Gemini 3 Flash")).toBe(30);
    expect(familyWeight("gemini-3-pro", "Gemini 3 Pro")).toBe(50);
    expect(familyWeight("flash-lite", "")).toBe(10);
    expect(familyWeight("haiku", "")).toBe(40);
    expect(familyWeight("sonnet", "")).toBe(60);
    expect(familyWeight("opus", "")).toBe(70);
    expect(familyWeight("fable", "")).toBe(90);
    expect(familyWeight("mythos-opus", "")).toBe(90);
    expect(familyWeight("gpt-5.5", "GPT-5.5")).toBe(50);
  });

  it("orders efforts light to heavy, unknown ones last in their given order", () => {
    expect(sortEfforts(["high", "zeta", "low", "alpha", "minimal", "max"])).toEqual(["minimal", "low", "high", "max", "zeta", "alpha"]);
  });

  it("orders models by band, then family weight, then name", () => {
    const steps = buildSteps([
      m("opus", "Claude Opus"),
      m("sonnet", "Claude Sonnet"),
      m("gpt-b", "GPT B"),
      m("gpt-a", "GPT A"),
      m("haiku", "Claude Haiku"),
      m("flash", "Gemini Flash"),
    ]);
    expect(steps.map((s) => s.model)).toEqual(["flash", "haiku", "gpt-a", "gpt-b", "sonnet", "opus"]);
    expect(steps.map((s) => s.tier)).toEqual(["light", "light", "standard", "standard", "standard", "strong"]);
  });

  it("expands variants, efforts, or a single step", () => {
    const steps = buildSteps([
      m("sonnet", "Sonnet", ["high", "low", "medium"]),
      m("gpt", "GPT", ["low"], { variants: [{ level: "", id: "gpt" }, { level: "high", id: "gpt-high" }] }),
      m("plain", "Plain"),
    ]);
    expect(steps.map((s) => [s.model, s.baseModel, s.effort, s.level, s.modelStart])).toEqual([
      ["gpt", "gpt", null, "", true],
      ["gpt-high", "gpt", null, "high", false],
      ["plain", "plain", null, null, true],
      ["sonnet", "sonnet", "low", null, true],
      ["sonnet", "sonnet", "medium", null, false],
      ["sonnet", "sonnet", "high", null, false],
    ]);
    // A single variant is no family: its efforts count.
    expect(buildSteps([m("x", "X", ["low", "high"], { variants: [{ level: "", id: "x" }] })]).map((s) => s.effort)).toEqual(["low", "high"]);
  });

  it("finds a step exactly, else the middle of its model, else -1", () => {
    const steps = buildSteps([m("haiku", "Haiku"), m("sonnet", "Sonnet", ["low", "medium", "high"]), m("opus", "Opus", ["low", "high"])]);
    expect(stepIndex(steps, "sonnet", "high")).toBe(3);
    expect(stepIndex(steps, "sonnet", null)).toBe(2);
    expect(stepIndex(steps, "opus", null)).toBe(5);
    expect(stepIndex(steps, "haiku", null)).toBe(0);
    expect(stepIndex(steps, "nope", "low")).toBe(-1);
    const family = buildSteps([m("gpt", "GPT", [], { variants: [{ level: "", id: "gpt" }, { level: "high", id: "gpt-high" }, { level: "xhigh", id: "gpt-xhigh" }] })]);
    expect(stepIndex(family, "gpt-high", null)).toBe(1);
  });

  it("marks band and model starts and band ranges", () => {
    const steps = buildSteps([m("haiku", "Haiku", ["low", "high"]), m("sonnet", "Sonnet", ["low", "high"]), m("opus", "Opus")]);
    expect(tierStarts(steps)).toEqual([0, 2, 4]);
    expect(modelStarts(steps)).toEqual([0, 2, 4]);
    expect(tierRanges(steps)).toEqual([
      { tier: "light", from: 0, to: 1 },
      { tier: "standard", from: 2, to: 3 },
      { tier: "strong", from: 4, to: 4 },
    ]);
    expect(tierStarts([])).toEqual([]);
  });

  it("rates speed, depth and usage from band and effort", () => {
    const steps = buildSteps([
      m("haiku", "Haiku", ["low", "medium", "high"]),
      m("sonnet", "Sonnet"),
      m("opus", "Opus", ["low", "high"]),
      m("llama", "Llama mini", [], { local: true }),
    ]);
    const at = (model: string, effort: string | null) => stepMeters(steps[stepIndex(steps, model, effort)], steps);
    expect(at("haiku", "low")).toEqual({ speed: 5, depth: 1, usage: 1 });
    expect(at("haiku", "medium")).toEqual({ speed: 4, depth: 2, usage: 2 });
    expect(at("sonnet", null)).toEqual({ speed: 3, depth: 3, usage: 3 });
    expect(at("opus", "low")).toEqual({ speed: 3, depth: 3, usage: 3 });
    expect(at("opus", "high")).toEqual({ speed: 1, depth: 5, usage: 5 });
    expect(at("llama", null).usage).toBe(0);
  });

  it("keeps the Auto range ordered and on the slider", () => {
    expect(clampRange(2, 5, 10)).toEqual({ lo: 2, hi: 5 });
    expect(clampRange(7, 3, 10)).toEqual({ lo: 3, hi: 7 });
    expect(clampRange(-4, 40, 10)).toEqual({ lo: 0, hi: 9 });
    expect(clampRange(3, 3, 0)).toEqual({ lo: 0, hi: 0 });
    expect(nearestThumb(1, 2, 8)).toBe("lo");
    expect(nearestThumb(7, 2, 8)).toBe("hi");
    expect(nearestThumb(5, 2, 8)).toBe("hi");
    expect(nearestThumb(4, 4, 4)).toBe("lo");
  });

  it("extracts version numbers and orders newer generations after older ones", () => {
    expect(versionNumber("claude-opus-5-5", "Claude Opus 5.5")).toBeCloseTo(5.05);
    expect(versionNumber("claude-opus-4-6-20251117", "Claude Opus 4.6")).toBeCloseTo(4.06);
    expect(versionNumber("gemini-3-pro", "Gemini 3 Pro")).toBe(3);
    expect(versionNumber("llama-3-8b", "Llama 3 8B")).toBe(3);
    expect(versionNumber("custom", "Custom")).toBe(0);
    const steps = buildSteps([m("claude-sonnet-5-5", "Claude Sonnet 5.5"), m("claude-sonnet-4-6", "Claude Sonnet 4.6")]);
    expect(steps.map((s) => s.model)).toEqual(["claude-sonnet-4-6", "claude-sonnet-5-5"]);
  });
});
