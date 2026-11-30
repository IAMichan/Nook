<script lang="ts">
  // One line that gives way in the middle (SwiftUI's `.truncationMode(.middle)`), which CSS cannot do by itself: the
  // start shrinks to "…" and the last few characters stay, so "verbeter-nook-compagnion-2c9e · Codex · main" reads
  // "verbeter-nook-comp… · Codex · main" instead of losing where it ends.
  let { text }: { text: string } = $props();
  // The end that always shows: a third of the text, at most 18 characters.
  const cut = $derived(Math.max(0, text.length - Math.min(18, Math.floor(text.length / 3))));
</script>

<span class="mid" title={text}><span class="head">{text.slice(0, cut)}</span><span class="tail">{text.slice(cut)}</span></span>

<style>
  .mid { display: inline-flex; min-width: 0; max-width: 100%; white-space: pre; }
  .head { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
  .tail { flex: none; }
</style>
