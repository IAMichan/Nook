// Dictation key helpers matching `nook_core::services::flow_hold::HoldKey` (UI-23).
// On Windows, Flow can listen to a held right-side modifier key alone (`RightControl`, `RightAlt`, `RightShift`,
// `RightWin`) via the low-level keyboard hook, or to an ordinary global shortcut recorded with `ShortcutField`.
import { readableShortcut } from "./accelerator";

export const FLOW_HOLD_KEYS = ["RightControl", "RightAlt", "RightShift", "RightWin"] as const;
export type FlowHoldKey = (typeof FLOW_HOLD_KEYS)[number];

/** Parses a Flow key setting into one of the four right-side modifier hold keys, or `null` for an ordinary shortcut. */
export function parseFlowHoldKey(setting: string): FlowHoldKey | null {
  const flat = setting.replace(/[\s+\-_]/g, "").toLowerCase();
  switch (flat) {
    case "rightcontrol":
    case "rightctrl":
    case "rcontrol":
    case "rctrl":
      return "RightControl";
    case "rightalt":
    case "rightoption":
    case "ralt":
    case "altgr":
      return "RightAlt";
    case "rightshift":
    case "rshift":
      return "RightShift";
    case "rightwin":
    case "rightwindows":
    case "rightmeta":
    case "rightcommand":
    case "rwin":
      return "RightWin";
    default:
      return null;
  }
}

/** Readable display name for the Flow dictation key: localized right-key label or formatted shortcut keycaps. */
export function formatFlowKey(setting: string, labels: Record<FlowHoldKey, string>): string {
  const hold = parseFlowHoldKey(setting);
  if (hold) return labels[hold];
  return readableShortcut(setting);
}
