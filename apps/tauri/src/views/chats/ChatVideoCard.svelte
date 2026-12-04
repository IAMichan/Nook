<script lang="ts">
  // Video message card (`ChatVideoBubble` on the Mac, CH-56): displays the cached first-frame still with duration
  // badge and play overlay, and switches to an inline `<video>` player right inside the bubble/card on click.
  import { connectorsApi } from "../../lib/connectors";
  import { formatMediaDuration } from "../../lib/chat-media-warmup";
  import { tr } from "../../lib/i18n.svelte";
  import Ico from "../../components/ui/Ico.svelte";

  let {
    chat,
    messageId,
    still = null,
    seconds = null,
    label,
    compact = false,
    onopen,
  }: {
    chat: string;
    messageId: string;
    still?: string | null;
    seconds?: number | null;
    label?: string;
    compact?: boolean;
    onopen?: () => void;
  } = $props();

  let videoUrl = $state<string | null>(null);
  let loading = $state(false);
  let error = $state<string | null>(null);

  const duration = $derived(formatMediaDuration(seconds));

  // Revoke any Blob URL when switching messages or unmounting.
  $effect(() => {
    const _key = `${chat}#${messageId}`;
    return () => {
      if (videoUrl) {
        URL.revokeObjectURL(videoUrl);
        videoUrl = null;
      }
      error = null;
      loading = false;
    };
  });

  async function playVideo() {
    if (videoUrl || loading || !chat || !messageId) return;
    loading = true;
    error = null;
    const reqChat = chat;
    const reqMsg = messageId;
    try {
      const { mime, base64 } = await connectorsApi.whatsappVideo(reqChat, reqMsg);
      const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes], { type: mime }));
      if (chat === reqChat && messageId === reqMsg) {
        videoUrl = url;
      } else {
        URL.revokeObjectURL(url);
      }
    } catch (e) {
      if (chat === reqChat && messageId === reqMsg) {
        error = String(e);
      }
    } finally {
      if (chat === reqChat && messageId === reqMsg) {
        loading = false;
      }
    }
  }
</script>

<div class="video-card" class:compact>
  {#if videoUrl}
    <div class="player-wrap">
      <!-- svelte-ignore a11y_media_has_caption -->
      <video class="player" controls autoplay playsinline src={videoUrl}></video>
      {#if onopen}
        <div class="player-bar">
          <span class="player-label">{label ?? tr("Video", "Video")}</span>
          <button type="button" class="open-btn" onclick={onopen} title={tr("Openen in app", "Open in app")}>
            <Ico name="external-link" size={12} />
            <span>{tr("Openen", "Open")}</span>
          </button>
        </div>
      {/if}
    </div>
  {:else}
    <button
      type="button"
      class="poster"
      class:has-still={!!still}
      disabled={loading}
      onclick={playVideo}
      aria-label={tr("Video afspelen", "Play video")}
    >
      {#if still}
        <img class="still" src={still} alt={label ?? tr("Video", "Video")} />
      {:else}
        <div class="placeholder">
          <Ico name="video" size={24} />
        </div>
      {/if}
      <span class="play-badge" class:loading>
        <Ico name="play" size={16} fill="currentColor" />
      </span>
      {#if duration}
        <span class="duration">{duration}</span>
      {/if}
      {#if loading}
        <span class="loading-pill">{tr("Video laden…", "Loading video…")}</span>
      {/if}
    </button>
    {#if error}
      <div class="error-row">
        <span class="error-text">{error}</span>
        {#if onopen}
          <button type="button" class="open-btn" onclick={onopen}>{tr("Openen", "Open")}</button>
        {/if}
      </div>
    {/if}
  {/if}
</div>

<style>
  .video-card {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    width: 100%;
    max-width: 300px;
  }
  .video-card.compact {
    max-width: 240px;
  }
  .poster {
    position: relative;
    display: flex;
    align-items: center;
    justify-content: center;
    width: 100%;
    min-width: 200px;
    aspect-ratio: 16 / 9;
    padding: 0;
    border: 1px solid var(--hairline);
    border-radius: var(--radius-control);
    background: var(--well);
    color: var(--paper);
    overflow: hidden;
    cursor: pointer;
  }
  .video-card.compact .poster {
    min-width: 170px;
  }
  .poster:hover:not(:disabled) .play-badge {
    transform: scale(1.06);
  }
  .poster:disabled {
    cursor: wait;
  }
  .still {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }
  .placeholder {
    display: flex;
    align-items: center;
    justify-content: center;
    width: 100%;
    height: 100%;
    color: var(--text3);
  }
  .play-badge {
    position: absolute;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 40px;
    height: 40px;
    border-radius: 999px;
    background: var(--surface);
    border: 1px solid var(--line2);
    color: var(--paper);
    transition: transform var(--motion-quick);
  }
  .play-badge.loading {
    opacity: 0.6;
  }
  .duration {
    position: absolute;
    right: var(--space-6);
    bottom: var(--space-6);
    padding: var(--space-2) var(--space-6);
    border-radius: var(--radius-chip);
    background: var(--surface);
    color: var(--paper);
    font: var(--text-caption);
    font-variant-numeric: tabular-nums;
  }
  .loading-pill {
    position: absolute;
    left: var(--space-6);
    bottom: var(--space-6);
    padding: var(--space-2) var(--space-6);
    border-radius: var(--radius-chip);
    background: var(--surface);
    color: var(--text-strong);
    font: var(--text-caption);
  }
  .player-wrap {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
  }
  .player {
    width: 100%;
    max-height: 240px;
    border-radius: var(--radius-control);
    background: var(--canvas);
    display: block;
  }
  .video-card.compact .player {
    max-height: 180px;
  }
  .player-bar,
  .error-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-8);
    min-width: 0;
  }
  .player-label {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font: var(--text-caption);
    color: var(--text2);
  }
  .error-text {
    flex: 1;
    min-width: 0;
    font: var(--text-caption);
    color: var(--coral);
    word-break: break-word;
  }
  .open-btn {
    flex: none;
    display: inline-flex;
    align-items: center;
    gap: var(--space-4);
    padding: var(--space-2) var(--space-8);
    border: 1px solid var(--line2);
    border-radius: var(--radius-chip);
    background: var(--surface);
    color: var(--text-strong);
    font: var(--text-caption);
    cursor: pointer;
  }
  .open-btn:hover {
    background: var(--smoke);
    color: var(--paper);
  }
</style>
