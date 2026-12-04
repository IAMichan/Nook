<script lang="ts">
  // Document message card (`ChatDocumentBubble` on the Mac, CH-56): shows a rendered first-page thumbnail when
  // available, or a compact paper-card text excerpt, above the filename and Open action.
  import { tr } from "../../lib/i18n.svelte";
  import Ico from "../../components/ui/Ico.svelte";

  let {
    label,
    image = null,
    excerpt = null,
    canOpen = false,
    onopen,
  }: {
    label: string;
    image?: string | null;
    excerpt?: string | null;
    canOpen?: boolean;
    onopen?: () => void;
  } = $props();
</script>

<div class="doc-card">
  {#if image}
    {#if canOpen && onopen}
      <button type="button" class="sheet" onclick={onopen} title={tr("Openen", "Open")}>
        <img class="page" src={image} alt={label} />
      </button>
    {:else}
      <div class="sheet">
        <img class="page" src={image} alt={label} />
      </div>
    {/if}
  {:else if excerpt}
    {#if canOpen && onopen}
      <button type="button" class="excerpt-box" onclick={onopen} title={tr("Openen", "Open")}>
        <span class="excerpt">{excerpt}</span>
      </button>
    {:else}
      <div class="excerpt-box">
        <span class="excerpt">{excerpt}</span>
      </div>
    {/if}
  {/if}
  <div class="doc-foot">
    <Ico name="file" size={14} />
    <span class="doc-name" title={label}>{label}</span>
    {#if canOpen && onopen}
      <button type="button" class="open-btn" onclick={onopen}>{tr("Openen", "Open")}</button>
    {/if}
  </div>
</div>

<style>
  .doc-card {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    width: 100%;
    max-width: 280px;
  }
  .sheet {
    display: block;
    width: 100%;
    padding: 0;
    border: 1px solid var(--hairline);
    border-radius: var(--radius-control);
    background: var(--well);
    overflow: hidden;
    cursor: pointer;
    text-align: left;
  }
  .page {
    display: block;
    width: 100%;
    max-height: 180px;
    object-fit: cover;
    object-position: top;
  }
  .excerpt-box {
    display: block;
    width: 100%;
    padding: var(--space-8);
    border: 1px solid var(--hairline);
    border-radius: var(--radius-control);
    background: var(--well);
    color: var(--text2);
    text-align: left;
    cursor: pointer;
  }
  .excerpt {
    display: -webkit-box;
    -webkit-line-clamp: 5;
    line-clamp: 5;
    -webkit-box-orient: vertical;
    overflow: hidden;
    white-space: pre-wrap;
    word-break: break-word;
    font: var(--text-caption);
    line-height: 1.4;
  }
  .doc-foot {
    display: flex;
    align-items: center;
    gap: var(--space-6);
    min-width: 0;
  }
  .doc-name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font: var(--text-detail);
    color: var(--text-strong);
  }
  .open-btn {
    flex: none;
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
