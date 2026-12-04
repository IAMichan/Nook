// Background media warmup (`ChatMediaWarmup` on the Mac) and media duration formatting for WhatsApp chats.
import { connectorsApi } from "./connectors";

export interface WarmupClock {
  now: () => number;
  setTimer: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  clearTimer: (id: ReturnType<typeof setTimeout>) => void;
}

const defaultClock: WarmupClock = {
  now: () => Date.now(),
  setTimer: (fn, ms) => setTimeout(fn, ms),
  clearTimer: (id) => clearTimeout(id),
};

/** Formats a video/audio duration in seconds as `0:14`, `1:05`, or `1:02:03`. */
export function formatMediaDuration(seconds: number | null | undefined): string | null {
  if (typeof seconds !== "number" || !Number.isFinite(seconds) || seconds < 0) return null;
  const total = Math.round(seconds);
  const hours = Math.floor(total / 3600);
  const mins = Math.floor((total % 3600) / 60);
  const secs = total % 60;
  if (hours > 0) {
    return `${hours}:${String(mins).padStart(2, "0")}:${String(secs).padStart(2, "0")}`;
  }
  return `${mins}:${String(secs).padStart(2, "0")}`;
}

/**
 * Warms a chat's newest media files and disk-cached thumbnails on hover or selection,
 * deduplicating in-flight requests and skipping chats already warmed within `cooldownMs`.
 */
export class ChatMediaWarmup {
  private readonly inFlight = new Set<string>();
  private readonly warmedAt = new Map<string, number>();
  private readonly pendingHover = new Map<string, ReturnType<typeof setTimeout>>();

  constructor(
    private readonly warmFn: (chat: string) => Promise<void>,
    private readonly options: {
      cooldownMs?: number;
      hoverDelayMs?: number;
      maxConcurrent?: number;
      clock?: WarmupClock;
    } = {},
  ) {}

  private get cooldownMs(): number {
    return this.options.cooldownMs ?? 120_000;
  }

  private get hoverDelayMs(): number {
    return this.options.hoverDelayMs ?? 120;
  }

  private get maxConcurrent(): number {
    return this.options.maxConcurrent ?? 2;
  }

  private get clock(): WarmupClock {
    return this.options.clock ?? defaultClock;
  }

  /** Schedules a warmup after a brief pointer dwell; cancelled if the pointer leaves early. */
  scheduleHover(chat: string): void {
    const id = chat.trim();
    if (!id || this.pendingHover.has(id) || !this.shouldWarm(id)) return;
    const timer = this.clock.setTimer(() => {
      this.pendingHover.delete(id);
      void this.warm(id);
    }, this.hoverDelayMs);
    this.pendingHover.set(id, timer);
  }

  /** Cancels a pending hover warmup for `chat` if it has not started yet. */
  cancelHover(chat: string): void {
    const id = chat.trim();
    const timer = this.pendingHover.get(id);
    if (timer === undefined) return;
    this.clock.clearTimer(timer);
    this.pendingHover.delete(id);
  }

  /** Returns true when `chat` is eligible to warm now. */
  shouldWarm(chat: string): boolean {
    const id = chat.trim();
    if (!id) return false;
    if (this.inFlight.has(id)) return false;
    const last = this.warmedAt.get(id);
    if (last !== undefined && this.clock.now() - last < this.cooldownMs) return false;
    return true;
  }

  /** Starts warming `chat` immediately if not already warm, in flight, or over concurrency limit. */
  async warm(chat: string): Promise<boolean> {
    const id = chat.trim();
    if (!this.shouldWarm(id) || this.inFlight.size >= this.maxConcurrent) return false;
    this.cancelHover(id);
    this.inFlight.add(id);
    try {
      await this.warmFn(id);
      this.warmedAt.set(id, this.clock.now());
      return true;
    } catch {
      return false;
    } finally {
      this.inFlight.delete(id);
    }
  }

  /** Clears tracked state (e.g. on disconnect). */
  reset(): void {
    for (const timer of this.pendingHover.values()) {
      this.clock.clearTimer(timer);
    }
    this.pendingHover.clear();
    this.inFlight.clear();
    this.warmedAt.clear();
  }
}

export const chatMediaWarmup = new ChatMediaWarmup((chat) => connectorsApi.whatsappWarmup(chat));

export function scheduleChatWarmup(chat: string): void {
  chatMediaWarmup.scheduleHover(chat);
}

export function cancelChatWarmup(chat: string): void {
  chatMediaWarmup.cancelHover(chat);
}
