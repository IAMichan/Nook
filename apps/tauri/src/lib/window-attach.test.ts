import { describe, expect, it } from "vitest";
import { ATTACH_DRAG_THRESHOLD, exceededAttachThreshold, shouldStartAttachDrag } from "./window-attach";

describe("window-attach helpers", () => {
  it("starts only on primary-button Alt-press", () => {
    expect(shouldStartAttachDrag({ button: 0, altKey: true })).toBe(true);
    expect(shouldStartAttachDrag({ button: 0, altKey: false })).toBe(false);
    expect(shouldStartAttachDrag({ button: 2, altKey: true })).toBe(false);
  });

  it("requires 4px movement before entering attach drag", () => {
    expect(ATTACH_DRAG_THRESHOLD).toBe(4);
    expect(exceededAttachThreshold(100, 100, 102, 102)).toBe(false);
    expect(exceededAttachThreshold(100, 100, 103, 102)).toBe(false);
    expect(exceededAttachThreshold(100, 100, 104, 100)).toBe(true);
    expect(exceededAttachThreshold(100, 100, 100, 96)).toBe(true);
    expect(exceededAttachThreshold(100, 100, 103, 103)).toBe(true);
  });
});
