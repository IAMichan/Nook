// Drag-the-orb window attach (`WindowAttach` on the Mac, SV-71): pure pointer threshold and target-filter helpers
// shared by Bar.svelte so Alt-dragging any bar surface highlights and attaches the window under the pointer.

/** Minimum pointer travel in pixels before an Alt-press turns into a window-attach drag (matches macOS 4pt). */
export const ATTACH_DRAG_THRESHOLD = 4;

/** Whether a pointerdown event should enter Alt-drag window attach mode. */
export function shouldStartAttachDrag(event: { button: number; altKey: boolean }): boolean {
  return event.button === 0 && event.altKey;
}

/** Whether pointer travel from `(startX, startY)` to `(x, y)` has reached the attach drag threshold. */
export function exceededAttachThreshold(startX: number, startY: number, x: number, y: number): boolean {
  const dx = x - startX;
  const dy = y - startY;
  return dx * dx + dy * dy >= ATTACH_DRAG_THRESHOLD * ATTACH_DRAG_THRESHOLD;
}

/**
 * Interactive child controls inside a bar strip/card/header that must keep their own click handling rather than
 * initiating an Alt-drag (`.orb-home` is intentionally allowed so Alt-dragging the orb works in the open panel too).
 */
export function isAttachIgnoredTarget(target: EventTarget | null): boolean {
  if (!target || typeof (target as Element).closest !== "function") return false;
  return Boolean(
    (target as Element).closest(
      "button:not(.orb-home), input, textarea, select, a, .header-capsule, .header-right, .stripbuttons, .card-inner",
    ),
  );
}
