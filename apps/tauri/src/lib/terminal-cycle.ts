// Next and previous terminal (`terminal.next` / `terminal.previous`, `TerminalCycle` on the Mac):
// the terminal `step` places from the current one among the terminals on screen, wrapping round the ends.

/// The terminal id to go to, or null when there is nothing to cycle to (fewer than two terminals or step === 0).
/// A current terminal that is not among `ids` starts from the first (forward) or the last (backward).
export function terminalCycleTarget<ID>(current: ID | null | undefined, ids: readonly ID[], step: number): ID | null {
  if (ids.length <= 1 || step === 0) return null;
  const index = current == null ? -1 : ids.indexOf(current);
  if (index < 0) return step > 0 ? ids[0] : ids[ids.length - 1];
  const count = ids.length;
  return ids[((index + step) % count + count) % count];
}
