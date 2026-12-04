import { describe, expect, it } from "vitest";
import { ANNOTATE_INKS, arrowWings, clamp01, cropPixels, fittedSize, inkColor } from "./screen-part-annotate";

describe("screen-part-annotate", () => {
  it("clamps coordinates into 0..1 and handles non-finite inputs", () => {
    expect(clamp01(-0.5)).toBe(0);
    expect(clamp01(1.8)).toBe(1);
    expect(clamp01(0.42)).toBe(0.42);
    expect(clamp01(Number.NaN)).toBe(0);
  });

  it("fits images into boxes while preserving aspect ratio", () => {
    expect(fittedSize(2000, 1000, 1000, 800)).toEqual({ width: 1000, height: 500 });
    expect(fittedSize(400, 800, 600, 400)).toEqual({ width: 200, height: 400 });
    expect(fittedSize(0, 100, 500, 300)).toEqual({ width: 500, height: 300 });
  });

  it("computes arrowhead wings symmetric about the shaft and skips tiny strokes", () => {
    expect(arrowWings({ x: 10, y: 10 }, { x: 12, y: 10 }, 15)).toBeNull();
    const wings = arrowWings({ x: 0, y: 0 }, { x: 100, y: 0 }, 15);
    expect(wings).not.toBeNull();
    if (wings) {
      const [left, right] = wings;
      // Shaft points right (+x), so both wings point back (-x) and symmetrically in +y / -y.
      expect(left.x).toBeLessThan(100);
      expect(right.x).toBeLessThan(100);
      expect(left.x).toBeCloseTo(right.x, 5);
      expect(left.y).toBeCloseTo(-right.y, 5);
      expect(Math.hypot(left.x - 100, left.y)).toBeCloseTo(15, 5);
    }
  });

  it("computes clamped pixel crop bounds from normalized fractions", () => {
    expect(cropPixels(1920, 1080, { x: 0.25, y: 0.5, w: 0.5, h: 0.25 })).toEqual({
      sx: 480,
      sy: 540,
      sw: 960,
      sh: 270,
    });
    expect(cropPixels(100, 100, { x: 0.9, y: 0.9, w: 0.5, h: 0.5 })).toEqual({
      sx: 90,
      sy: 90,
      sw: 10,
      sh: 10,
    });
  });

  it("exposes all four macOS annotation ink colors", () => {
    expect(ANNOTATE_INKS.map((i) => i.id)).toEqual(["red", "yellow", "blue", "white"]);
    expect(inkColor("blue")).toBe("rgb(59, 158, 255)");
  });
});
