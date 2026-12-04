import { describe, expect, it } from "vitest";
import { pickCaptureSession } from "./window-capture";

describe("pickCaptureSession", () => {
  const runs = [
    { id: "old", title: "Older", archived: false, updatedAt: "2026-11-01T10:00:00Z" },
    { id: "latest", title: "Latest", archived: false, updatedAt: "2026-11-02T12:00:00Z" },
    { id: "arch", title: "Archived", archived: true, updatedAt: "2026-11-03T12:00:00Z" },
  ];

  it("picks the currently selected non-archived run first", () => {
    expect(pickCaptureSession("run:old", runs)?.id).toBe("old");
  });

  it("falls back to the most recently updated non-archived run when selection is archived or missing", () => {
    expect(pickCaptureSession("run:arch", runs)?.id).toBe("latest");
    expect(pickCaptureSession(null, runs)?.id).toBe("latest");
    expect(pickCaptureSession("new", runs)?.id).toBe("latest");
  });

  it("returns null when all runs are archived or none exist", () => {
    expect(pickCaptureSession("run:arch", [runs[2]])).toBeNull();
    expect(pickCaptureSession(null, [])).toBeNull();
  });
});
