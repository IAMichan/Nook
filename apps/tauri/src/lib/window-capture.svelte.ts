// Main-window listener for front-window captures (`AppModel+WindowCapture` on the Mac, SV-70): delivers the captured
// window's picture and accessibility/OCR text file into the active agent session composer, or falls back to Nook chat.
import { agents } from "./agents.svelte";
import { attachments } from "./attachments.svelte";
import { nook } from "./state.svelte";
import { serviceEvents, services, type WindowCaptureDelivery } from "./services";
import { toast } from "./toast.svelte";
import { composerInbox } from "./workspace/composer-inbox.svelte";
import { workspace } from "./workspace/store.svelte";
import { pickCaptureSession } from "./window-capture";

const handledIds = new Set<string>();

export function startWindowCaptureListener(options: {
  onOpenAgents: () => void;
  onOpenChat: () => void;
}): () => void {
  const handleDelivery = async (delivery: WindowCaptureDelivery | null) => {
    if (!delivery || handledIds.has(delivery.id)) return;
    if (delivery.target === "chat" && nook.settings?.showBar) {
      // Handled by the bar's compact Composer via attachments.start().
      return;
    }
    handledIds.add(delivery.id);
    if (handledIds.size > 32) {
      const first = handledIds.values().next().value;
      if (first) handledIds.delete(first);
    }

    if (delivery.target === "session") {
      if (!workspace.runs.length) {
        await workspace.refresh().catch(() => {});
      }
      const run = pickCaptureSession(agents.selectedId, workspace.runs);
      if (run) {
        composerInbox.addWindowCapture(run.id, {
          imagePath: delivery.imagePath,
          textPath: delivery.textPath,
          name: delivery.name,
          sessionTitle: run.title,
        });
        agents.select(`run:${run.id}`);
        options.onOpenAgents();
        return;
      }
    }

    // Either the user chose Nook chat or no non-archived session exists.
    attachments.queueWindowCapture(delivery, true);
    options.onOpenChat();
  };

  // Pick up any capture that opened the main window before the event listener attached.
  services
    .windowCaptureTake(nook.settings?.showBar ? "session" : undefined)
    .then(handleDelivery)
    .catch(() => {});

  const unCapture = serviceEvents.onWindowCapture((delivery) => {
    void handleDelivery(delivery);
  });
  const unNotice = serviceEvents.onWindowCaptureNotice((notice) => {
    if (notice.level === "warning") toast.warning(notice.message);
    else toast.error(notice.message);
  });

  return () => {
    unCapture.then((f) => f());
    unNotice.then((f) => f());
  };
}
