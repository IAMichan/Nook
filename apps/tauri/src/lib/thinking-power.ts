// "Thinking power" (`ThinkingPower` on the Mac): every model of a place in the model picker with every effort it takes,
// as one row of steps from light to heavy. The slider (`ThinkingPowerSlider`) walks these steps; a model without an
// effort choice is a single step, a model family with variants is one step per variant. Pure, so it is unit tested.

export type Tier = "light" | "standard" | "strong";

export const TIERS: readonly Tier[] = ["light", "standard", "strong"];

/** A model as the slider sees it. `variants` are the family's members in order; level "" is the default member. */
export interface ThinkingModel {
  id: string;
  name: string;
  efforts: string[];
  variants?: { level: string; id: string }[];
  /** Runs on this computer: no usage. */
  local?: boolean;
}

/** One stop on the slider. `effort` null: the model runs at its own default. */
export interface ThinkingStep {
  /** The model to run (a variant's own id for a family member). */
  model: string;
  /** The model this step belongs to in the list (the family's id for a variant). */
  baseModel: string;
  name: string;
  tier: Tier;
  effort: string | null;
  /** The variant's level ("" = default member, null = not a variant). */
  level: string | null;
  /** The first step of its model. */
  modelStart: boolean;
  local: boolean;
}

/** The lowercased words of a model's id and name. */
const wordsOf = (id: string, name: string) => `${id} ${name}`.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);

const LIGHT_WORDS = ["haiku", "mini", "nano", "flash", "lite", "small", "fast", "spark", "instant"];
const STRONG_WORDS = ["opus", "fable", "max", "pro", "ultra", "large"];

/** The band a model belongs in, by the words of its id and name (the Mac's `AutoModel.tier`). */
export function tierOf(id: string, name: string): Tier {
  const words = wordsOf(id, name);
  if (words.some((w) => LIGHT_WORDS.includes(w))) return "light";
  if (words.some((w) => STRONG_WORDS.includes(w))) return "strong";
  return "standard";
}

const FAMILY_WEIGHTS: [string[], number][] = [
  [["lite", "nano"], 10],
  [["mini", "small", "spark", "instant"], 20],
  [["flash"], 30],
  [["haiku"], 40],
  [["fable", "mythos"], 90],
  [["opus"], 70],
  [["max"], 65],
  [["codex"], 62],
  [["sonnet"], 60],
];

/** Order inside a band: lighter families before heavier ones, by whole words; first match wins, unknown weigh 50. */
export function familyWeight(id: string, name: string): number {
  const words = wordsOf(id, name);
  return FAMILY_WEIGHTS.find(([hints]) => hints.some((h) => words.includes(h)))?.[1] ?? 50;
}

function parseVersion(text: string): number | null {
  const lower = text.toLowerCase();
  const dotted = lower.match(/(?<![0-9a-z])([1-9][0-9]?)\.([0-9]{1,2})(?![0-9a-z])/);
  if (dotted) {
    const major = Number(dotted[1]);
    if (major <= 20) return major + Number(dotted[2]) / 100;
  }
  const dashed = lower.match(/(?:^|[-_\s])([1-9][0-9]?)-([0-9]{1,2})(?=$|[-_\s])/);
  if (dashed) {
    const major = Number(dashed[1]);
    if (major <= 20) return major + Number(dashed[2]) / 100;
  }
  const solo = lower.match(/(?<![0-9a-z.])([1-9][0-9]?)(?![0-9a-z.])/);
  if (solo) {
    const major = Number(solo[1]);
    if (major <= 20) return major;
  }
  return null;
}

/** Generation/version read from a model's name or id (e.g. 5.5 -> 5.05, 4-6 -> 4.06), ignoring dates and 8b/200k. */
export function versionNumber(id: string, name: string): number {
  for (const source of [name, id]) {
    if (!source) continue;
    const v = parseVersion(source);
    if (v !== null) return v;
  }
  return 0;
}

export const EFFORT_ORDER = ["minimal", "low", "medium", "high", "xhigh", "max", "thinking"];

/** The efforts lightest first; unknown levels after the known ones, in their given order. */
export function sortEfforts(efforts: readonly string[]): string[] {
  const rank = (e: string) => {
    const i = EFFORT_ORDER.indexOf(e);
    return i < 0 ? EFFORT_ORDER.length : i;
  };
  return efforts.map((e, i) => ({ e, i })).sort((a, b) => rank(a.e) - rank(b.e) || a.i - b.i).map((x) => x.e);
}

const tierRank = (tier: Tier) => TIERS.indexOf(tier);

/** All steps, lightest first. */
export function buildSteps(models: readonly ThinkingModel[]): ThinkingStep[] {
  return models
    .map((m) => ({ m, tier: tierOf(m.id, m.name), weight: familyWeight(m.id, m.name), version: versionNumber(m.id, m.name) }))
    .sort((a, b) => tierRank(a.tier) - tierRank(b.tier) || a.weight - b.weight || a.version - b.version || a.m.name.localeCompare(b.m.name))
    .flatMap(({ m, tier }) => {
      const base = { baseModel: m.id, name: m.name, tier, local: !!m.local };
      let steps: Omit<ThinkingStep, "modelStart">[];
      if (m.variants && m.variants.length > 1) {
        steps = m.variants.map((v) => ({ ...base, model: v.id, effort: null, level: v.level }));
      } else if (m.efforts.length) {
        steps = sortEfforts(m.efforts).map((effort) => ({ ...base, model: m.id, effort, level: null }));
      } else {
        steps = [{ ...base, model: m.id, effort: null, level: null }];
      }
      return steps.map((s, i) => ({ ...s, modelStart: i === 0 }));
    });
}

/** Indexes where a new band begins, 0 included. */
export function tierStarts(steps: readonly ThinkingStep[]): number[] {
  return steps.flatMap((s, i) => (i === 0 || steps[i - 1].tier !== s.tier ? [i] : []));
}

/** Indexes where a new model begins. */
export function modelStarts(steps: readonly ThinkingStep[]): number[] {
  return steps.flatMap((s, i) => (s.modelStart ? [i] : []));
}

/** Each band with its first and last step. */
export function tierRanges(steps: readonly ThinkingStep[]): { tier: Tier; from: number; to: number }[] {
  const starts = tierStarts(steps);
  return starts.map((from, k) => ({ tier: steps[from].tier, from, to: (starts[k + 1] ?? steps.length) - 1 }));
}

const belongsTo = (step: ThinkingStep, model: string) => step.model === model || step.baseModel === model;

/** The step of a pick: exact (model, effort), else the middle step of that model, else -1. */
export function stepIndex(steps: readonly ThinkingStep[], model: string, effort: string | null): number {
  const exact = steps.findIndex((s) => s.model === model && s.effort === effort);
  if (exact >= 0) return exact;
  const own = steps.flatMap((s, i) => (belongsTo(s, model) ? [i] : []));
  return own.length ? own[Math.floor(own.length / 2)] : -1;
}

export interface Meters {
  /** 1 (takes its time) to 5 (instant). */
  speed: number;
  /** 1 (basic) to 5 (maximum). */
  depth: number;
  /** 0 (free, local) to 5 (very high). */
  usage: number;
}

const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));

/** Speed, depth and usage of a step for the meters: a rough guide from band and effort, not a measurement. */
export function stepMeters(step: ThinkingStep, steps: readonly ThinkingStep[]): Meters {
  const own = steps.filter((s) => s.baseModel === step.baseModel);
  const pos = own.findIndex((s) => s.model === step.model && s.effort === step.effort);
  const effortPos = own.length <= 1 || pos < 0 ? 1 : (pos / (own.length - 1)) * 2;
  const raw = Math.round(tierRank(step.tier) + effortPos);
  return {
    speed: clamp(5 - raw, 1, 5),
    depth: clamp(1 + raw, 1, 5),
    usage: step.local ? 0 : clamp(1 + raw, 1, 5),
  };
}

/** The Auto range kept in order and on the slider. */
export function clampRange(lo: number, hi: number, count: number): { lo: number; hi: number } {
  const last = Math.max(0, count - 1);
  const a = clamp(Math.round(lo), 0, last);
  const b = clamp(Math.round(hi), 0, last);
  return a <= b ? { lo: a, hi: b } : { lo: b, hi: a };
}

/** Which thumb a click at `index` moves: the nearer one; on a tie the lower one when left of the upper, else the upper. */
export function nearestThumb(index: number, lo: number, hi: number): "lo" | "hi" {
  const dLo = Math.abs(index - lo);
  const dHi = Math.abs(index - hi);
  if (dLo < dHi) return "lo";
  if (dHi < dLo) return "hi";
  return index <= lo ? "lo" : "hi";
}
