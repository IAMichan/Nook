import { describe, expect, it } from "vitest";
import { FLOW_HOLD_KEYS, formatFlowKey, parseFlowHoldKey, type FlowHoldKey } from "./flow-keys";

const labels: Record<FlowHoldKey, string> = {
  RightControl: "Right Ctrl",
  RightAlt: "Right Alt",
  RightShift: "Right Shift",
  RightWin: "Right Win",
};

describe("flow-keys", () => {
  it("parses all right-side hold keys and aliases", () => {
    for (const key of FLOW_HOLD_KEYS) {
      expect(parseFlowHoldKey(key)).toBe(key);
    }
    expect(parseFlowHoldKey("Right Ctrl")).toBe("RightControl");
    expect(parseFlowHoldKey("AltGr")).toBe("RightAlt");
    expect(parseFlowHoldKey("right_shift")).toBe("RightShift");
    expect(parseFlowHoldKey("RightWindows")).toBe("RightWin");
    expect(parseFlowHoldKey("Alt+Space")).toBeNull();
    expect(parseFlowHoldKey("Control+Alt+D")).toBeNull();
  });

  it("formats hold keys with localized labels and falls back to readableShortcut", () => {
    expect(formatFlowKey("RightControl", labels)).toBe("Right Ctrl");
    expect(formatFlowKey("RightAlt", labels)).toBe("Right Alt");
    expect(formatFlowKey("Alt+Space", labels)).not.toBe("");
  });
});
