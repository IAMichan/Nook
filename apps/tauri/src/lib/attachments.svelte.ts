// Afbeeldingen die naar het invoerveld van de balk moeten (een schermdeel of een vastgelegd venster). De balk en het
// hoofdvenster luisteren altijd; het gekozen invoerveld neemt ze zodra het er is.
import { serviceEvents, services, type WindowCaptureDelivery } from "./services";

export interface Attachment {
  mediaType: string;
  base64: string;
}

export interface ChatWindowCapture {
  id: string;
  mediaType: string;
  base64: string;
  name: string;
  text: string;
  /** True when the main window's chat composer should take this instead of the bar's compact composer. */
  forMain: boolean;
}

class Attachments {
  pending = $state<Attachment[]>([]);
  pendingCapture = $state<ChatWindowCapture | null>(null);
  private started = false;
  private lastCaptureId = "";

  start() {
    if (this.started) return;
    this.started = true;
    serviceEvents.onAttachImage((img) => (this.pending = [...this.pending, img]));
    serviceEvents.onWindowCapture((delivery) => {
      if (delivery.target === "chat") this.queueWindowCapture(delivery, false);
    });
  }

  /** Checks for a pending chat window capture when the compact bar composer mounts. */
  pollCompactCapture() {
    services
      .windowCaptureTake("chat")
      .then((delivery) => {
        if (delivery && delivery.target === "chat") this.queueWindowCapture(delivery, false);
      })
      .catch(() => {});
  }

  /** Queues a front-window capture for the Nook chat composer (deduplicated by capture id). */
  queueWindowCapture(delivery: WindowCaptureDelivery, forMain: boolean) {
    if (delivery.id === this.lastCaptureId || this.pendingCapture?.id === delivery.id) return;
    this.pendingCapture = {
      id: delivery.id,
      mediaType: delivery.mediaType,
      base64: delivery.imageBase64,
      name: delivery.name,
      text: delivery.chatDescription,
      forMain,
    };
  }

  take(): Attachment[] {
    const all = this.pending;
    this.pending = [];
    return all;
  }

  /** Takes the pending window capture when this composer (`compact` = bar, `!compact` = main) is its target. */
  takeCapture(compact: boolean): ChatWindowCapture | null {
    const cur = this.pendingCapture;
    if (!cur) return null;
    if (compact === cur.forMain) return null;
    this.pendingCapture = null;
    this.lastCaptureId = cur.id;
    return cur;
  }
}

export const attachments = new Attachments();
