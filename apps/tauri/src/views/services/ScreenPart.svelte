<script lang="ts">
  // Screen region capture (SV-74): drag a frame over the screenshot, optionally annotate with arrows, boxes and a pen
  // (matching macOS `ScreenPart.swift`), then ask Nook, paste into the app you were in, or copy to the clipboard.
  import { untrack } from "svelte";
  import Ico from "../../components/ui/Ico.svelte";
  import { tr } from "../../lib/i18n.svelte";
  import {
    ANNOTATE_INKS,
    type AnnotateInkId,
    type AnnotateTool,
    type AnnotationMark,
    type CropFraction,
    clamp01,
    cropPixels,
    drawMark,
    fittedSize,
    renderAnnotatedCrop,
  } from "../../lib/screen-part-annotate";
  import { services } from "../../lib/services";

  let image = $state<string | null>(null);
  let imgEl = $state<HTMLImageElement | null>(null);
  let targetApp = $state<string | null>(null);
  let nativeSize = $state<{ width: number; height: number } | null>(null);

  let start = $state<{ x: number; y: number } | null>(null);
  let end = $state<{ x: number; y: number } | null>(null);
  let dragging = $state(false);
  let busy = $state(false);
  let error = $state<string | null>(null);

  // Committed annotations for the current crop, plus the full-DPI rendered PNG preview.
  let marks = $state<AnnotationMark[]>([]);
  let annotatedPreview = $state<string | null>(null);

  // Annotation stage state (matches macOS `CaptureAnnotationView`).
  let annotating = $state(false);
  let draftMarks = $state<AnnotationMark[]>([]);
  let drawing = $state<AnnotationMark | null>(null);
  let tool = $state<AnnotateTool>("arrow");
  let color = $state<AnnotateInkId>("red");
  let stageEl = $state<HTMLDivElement | null>(null);
  let stageSize = $state<{ width: number; height: number }>({ width: 960, height: 600 });
  let canvasEl = $state<HTMLCanvasElement | null>(null);

  $effect(() => {
    let alive = true;
    services
      .partState()
      .then((state) => {
        if (!alive) return;
        if (state) {
          image = state.image;
          targetApp = state.targetApp;
          nativeSize = { width: state.width, height: state.height };
          return;
        }
        return services.partImage().then((fallback) => {
          if (alive) image = fallback;
        });
      })
      .catch(() => {
        services.partImage().then((fallback) => {
          if (alive) image = fallback;
        });
      });
    return () => {
      alive = false;
    };
  });

  // Preload the captured screenshot into an HTMLImageElement for lossless full-DPI crop/annotation rendering.
  $effect(() => {
    const src = image;
    if (!src) {
      imgEl = null;
      return;
    }
    const img = new Image();
    img.onload = () => {
      imgEl = img;
      if (!nativeSize) {
        nativeSize = { width: img.naturalWidth, height: img.naturalHeight };
      }
    };
    img.src = src;
  });

  const rect = $derived(
    start && end
      ? {
          x: Math.min(start.x, end.x),
          y: Math.min(start.y, end.y),
          w: Math.abs(end.x - start.x),
          h: Math.abs(end.y - start.y),
        }
      : null,
  );

  const hasSelection = $derived(!!rect && rect.w > 4 && rect.h > 4);

  const cropFraction = $derived.by<CropFraction | null>(() => {
    if (!rect || rect.w < 4 || rect.h < 4) return null;
    const W = Math.max(1, window.innerWidth);
    const H = Math.max(1, window.innerHeight);
    return {
      x: clamp01(rect.x / W),
      y: clamp01(rect.y / H),
      w: clamp01(rect.w / W),
      h: clamp01(rect.h / H),
    };
  });

  const selectionPixels = $derived.by(() => {
    if (!cropFraction) return null;
    const nw = nativeSize?.width ?? imgEl?.naturalWidth ?? window.innerWidth;
    const nh = nativeSize?.height ?? imgEl?.naturalHeight ?? window.innerHeight;
    const { sw, sh } = cropPixels(nw, nh, cropFraction);
    return { width: sw, height: sh };
  });

  const toolsPosition = $derived.by(() => {
    if (!rect) return { left: 12, top: 12 };
    const W = window.innerWidth;
    const H = window.innerHeight;
    const estimatedWidth = targetApp ? 560 : 420;
    const left = Math.max(12, Math.min(rect.x, W - estimatedWidth - 12));
    const below = rect.y + rect.h + 10;
    const top = below + 46 <= H ? below : Math.max(12, rect.y - 52);
    return { left, top };
  });

  const fitted = $derived.by(() => {
    const px = selectionPixels;
    if (!px) return { width: 400, height: 300 };
    return fittedSize(px.width, px.height, Math.max(200, stageSize.width - 32), Math.max(160, stageSize.height - 32));
  });

  // Track annotation stage dimensions when annotating is active.
  $effect(() => {
    if (!annotating || !stageEl) return;
    const measure = () => {
      if (!stageEl) return;
      stageSize = { width: stageEl.clientWidth, height: stageEl.clientHeight };
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(stageEl);
    return () => ro.disconnect();
  });

  // Redraw the annotation canvas whenever image, crop, fitted dimensions, or marks change.
  $effect(() => {
    if (!annotating || !canvasEl || !imgEl || !cropFraction) return;
    const w = Math.max(1, Math.round(fitted.width));
    const h = Math.max(1, Math.round(fitted.height));
    const dpr = Math.max(1, window.devicePixelRatio || 1);
    canvasEl.width = Math.round(w * dpr);
    canvasEl.height = Math.round(h * dpr);
    const ctx = canvasEl.getContext("2d");
    if (!ctx) return;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    const { sx, sy, sw, sh } = cropPixels(imgEl.naturalWidth, imgEl.naturalHeight, cropFraction);
    ctx.drawImage(imgEl, sx, sy, sw, sh, 0, 0, w, h);
    const all = drawing ? [...draftMarks, drawing] : draftMarks;
    for (const mark of all) {
      drawMark(ctx, mark, w, h, 3);
    }
  });

  function inkLabel(id: AnnotateInkId): string {
    switch (id) {
      case "red":
        return tr("Rode kleur", "Red ink");
      case "yellow":
        return tr("Gele kleur", "Yellow ink");
      case "blue":
        return tr("Blauwe kleur", "Blue ink");
      case "white":
        return tr("Witte kleur", "White ink");
    }
  }

  function down(e: PointerEvent) {
    if (annotating) return;
    if ((e.target as HTMLElement).closest("button, .tools")) return;
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    start = { x: e.clientX, y: e.clientY };
    end = start;
    dragging = true;
    marks = [];
    annotatedPreview = null;
    error = null;
  }

  function move(e: PointerEvent) {
    if (dragging) end = { x: e.clientX, y: e.clientY };
  }

  function up() {
    dragging = false;
  }

  function openAnnotator() {
    if (!hasSelection || !imgEl) return;
    draftMarks = marks.map((m) => ({ ...m, points: m.points.map((p) => ({ ...p })) }));
    drawing = null;
    annotating = true;
    error = null;
  }

  function cancelAnnotator() {
    drawing = null;
    annotating = false;
  }

  function commitAnnotator() {
    if (drawing) {
      draftMarks = [...draftMarks, drawing];
      drawing = null;
    }
    marks = draftMarks;
    if (marks.length > 0 && imgEl && cropFraction) {
      try {
        annotatedPreview = renderAnnotatedCrop(imgEl, cropFraction, marks);
      } catch (e) {
        error = String(e);
      }
    } else {
      annotatedPreview = null;
    }
    annotating = false;
  }

  function undoMark() {
    if (draftMarks.length > 0) {
      draftMarks = draftMarks.slice(0, -1);
    }
  }

  function clearMarks() {
    draftMarks = [];
    drawing = null;
  }

  function canvasPoint(e: PointerEvent): { x: number; y: number } | null {
    if (!canvasEl) return null;
    const bounds = canvasEl.getBoundingClientRect();
    if (bounds.width <= 0 || bounds.height <= 0) return null;
    return {
      x: clamp01((e.clientX - bounds.left) / bounds.width),
      y: clamp01((e.clientY - bounds.top) / bounds.height),
    };
  }

  function annotateDown(e: PointerEvent) {
    const pt = canvasPoint(e);
    if (!pt || !canvasEl) return;
    canvasEl.setPointerCapture(e.pointerId);
    drawing = { tool, color, points: [pt, pt] };
  }

  function annotateMove(e: PointerEvent) {
    if (!drawing) return;
    const pt = canvasPoint(e);
    if (!pt) return;
    if (drawing.tool === "pen") {
      drawing = { ...drawing, points: [...drawing.points, pt] };
    } else {
      drawing = { ...drawing, points: [drawing.points[0], pt] };
    }
  }

  function annotateUp() {
    if (!drawing) return;
    draftMarks = [...draftMarks, drawing];
    drawing = null;
  }

  async function finish(action: "ask" | "copy" | "paste") {
    if (!cropFraction || busy) return;
    busy = true;
    error = null;
    try {
      let annotatedPng: string | null = null;
      if (marks.length > 0 && imgEl) {
        annotatedPng = annotatedPreview ?? renderAnnotatedCrop(imgEl, cropFraction, marks);
      }
      await services.partFinish(cropFraction.x, cropFraction.y, cropFraction.w, cropFraction.h, action === "copy", {
        action,
        annotatedPng,
      });
    } catch (e) {
      error = String(e);
      busy = false;
    }
  }

  function key(e: KeyboardEvent) {
    if (annotating) {
      if (e.key === "Escape") {
        e.preventDefault();
        cancelAnnotator();
      } else if (e.key === "Enter") {
        e.preventDefault();
        commitAnnotator();
      } else if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "z") {
        e.preventDefault();
        undoMark();
      }
      return;
    }
    if (e.key === "Escape") {
      services.partCancel();
    } else if (e.key === "Enter" && hasSelection) {
      untrack(() => finish("ask"));
    }
  }
</script>

<svelte:window onkeydown={key} />

{#if annotating}
  <div class="annotator">
    <header class="annotate-bar">
      <div class="bar-group" role="group" aria-label={tr("Annoteren", "Annotate")}>
        <button
          type="button"
          class="tool-btn"
          class:active={tool === "arrow"}
          onclick={() => (tool = "arrow")}
          title={tr("Pijl", "Arrow")}
          aria-label={tr("Pijl", "Arrow")}
          aria-pressed={tool === "arrow"}
        >
          <Ico name="arrow-up-right" size={15} />
        </button>
        <button
          type="button"
          class="tool-btn"
          class:active={tool === "box"}
          onclick={() => (tool = "box")}
          title={tr("Kader", "Box")}
          aria-label={tr("Kader", "Box")}
          aria-pressed={tool === "box"}
        >
          <Ico name="square" size={14} />
        </button>
        <button
          type="button"
          class="tool-btn"
          class:active={tool === "pen"}
          onclick={() => (tool = "pen")}
          title={tr("Pen", "Pen")}
          aria-label={tr("Pen", "Pen")}
          aria-pressed={tool === "pen"}
        >
          <Ico name="pencil" size={14} />
        </button>
      </div>

      <span class="divider" aria-hidden="true"></span>

      <div class="bar-group inks" role="radiogroup" aria-label={tr("Kleur", "Color")}>
        {#each ANNOTATE_INKS as ink (ink.id)}
          <button
            type="button"
            class="ink-dot {ink.tokenClass}"
            class:selected={color === ink.id}
            onclick={() => (color = ink.id)}
            aria-label={inkLabel(ink.id)}
            aria-checked={color === ink.id}
            role="radio"
          ></button>
        {/each}
      </div>

      <span class="divider" aria-hidden="true"></span>

      <div class="bar-group">
        <button
          type="button"
          class="tool-btn"
          onclick={undoMark}
          disabled={draftMarks.length === 0}
          title={tr("Ongedaan maken", "Undo")}
          aria-label={tr("Ongedaan maken", "Undo")}
        >
          <Ico name="undo-2" size={15} />
        </button>
        {#if draftMarks.length > 0}
          <button type="button" class="ghost" onclick={clearMarks}>
            {tr("Markeringen wissen", "Clear marks")}
          </button>
        {/if}
      </div>

      <span class="spacer"></span>

      <div class="bar-group">
        <button type="button" class="ghost" onclick={cancelAnnotator}>{tr("Annuleren", "Cancel")}</button>
        <button type="button" class="primary" onclick={commitAnnotator}>
          <Ico name="check" size={14} />
          <span>{tr("Klaar", "Done")}</span>
        </button>
      </div>
    </header>

    <div class="stage" bind:this={stageEl}>
      <canvas
        bind:this={canvasEl}
        class="annotate-canvas"
        style="width:{fitted.width}px;height:{fitted.height}px"
        onpointerdown={annotateDown}
        onpointermove={annotateMove}
        onpointerup={annotateUp}
        onpointercancel={annotateUp}
      ></canvas>
    </div>
  </div>
{:else}
  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <div class="part" style={image ? `background-image:url(${image})` : ""} onpointerdown={down} onpointermove={move} onpointerup={up}>
    <div class="shade" class:has={!!rect}></div>
    {#if rect}
      <div
        class="frame"
        style="left:{rect.x}px;top:{rect.y}px;width:{rect.w}px;height:{rect.h}px;{!annotatedPreview && image ? `background-image:url(${image});background-position:-${rect.x}px -${rect.y}px` : ''}"
      >
        {#if annotatedPreview}
          <img class="marked-preview" src={annotatedPreview} alt="" draggable="false" />
        {/if}
        {#if selectionPixels}
          <span class="dims">{selectionPixels.width} × {selectionPixels.height}</span>
        {/if}
      </div>
      {#if !dragging && hasSelection}
        <div class="tools" style="left:{toolsPosition.left}px;top:{toolsPosition.top}px">
          <button type="button" class="primary" disabled={busy} onclick={() => finish("ask")}>
            <Ico name="sparkles" size={14} />
            <span>{tr("Vraag Nook", "Ask Nook")}</span>
          </button>
          {#if targetApp}
            <button type="button" disabled={busy} onclick={() => finish("paste")}>
              <Ico name="arrow-right-to-line" size={14} />
              <span>{tr("Plak in {app}", "Paste in {app}", { app: targetApp })}</span>
            </button>
          {/if}
          <button type="button" disabled={busy} onclick={() => finish("copy")}>
            <Ico name="copy" size={14} />
            <span>{tr("Kopiëren", "Copy")}</span>
          </button>
          <button type="button" disabled={busy || !imgEl} onclick={openAnnotator}>
            <Ico name="pencil" size={14} />
            <span>{tr("Annoteren", "Annotate")}</span>
            {#if marks.length > 0}
              <span class="mark-count">{marks.length}</span>
            {/if}
          </button>
          <button type="button" class="ghost" disabled={busy} onclick={() => services.partCancel()}>
            {tr("Annuleren", "Cancel")}
          </button>
        </div>
      {/if}
    {:else}
      <div class="hint">{tr("Trek een kader om een stuk van je scherm. Esc annuleert.", "Drag a frame around a part of your screen. Esc cancels.")}</div>
    {/if}
    {#if error}<div class="hint err">{error}</div>{/if}
  </div>
{/if}

<style>
  .part {
    position: fixed;
    inset: 0;
    cursor: crosshair;
    background-size: 100% 100%;
    background-color: var(--notch);
    user-select: none;
  }
  .shade {
    position: absolute;
    inset: 0;
    background: color-mix(in srgb, var(--notch) 35%, transparent);
    pointer-events: none;
  }
  .frame {
    position: absolute;
    border: 2px solid var(--paper);
    box-shadow: 0 0 0 1px color-mix(in srgb, var(--notch) 50%, transparent);
    background-size: 100vw 100vh;
    pointer-events: none;
    overflow: hidden;
  }
  .marked-preview {
    display: block;
    width: 100%;
    height: 100%;
    object-fit: fill;
  }
  .dims {
    position: absolute;
    top: var(--space-4);
    left: var(--space-4);
    padding: 2px var(--space-6);
    border-radius: var(--radius-control);
    background: color-mix(in srgb, var(--notch) 82%, transparent);
    color: var(--paper);
    font: var(--text-caption);
    font-variant-numeric: tabular-nums;
  }
  .tools {
    position: absolute;
    display: flex;
    align-items: center;
    gap: var(--space-6);
    background: var(--notch);
    padding: var(--space-6);
    border-radius: var(--radius-panel);
    border: 1px solid var(--line2);
    cursor: default;
  }
  .tools button,
  .annotate-bar button {
    display: inline-flex;
    align-items: center;
    gap: var(--space-6);
    white-space: nowrap;
  }
  .mark-count {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-width: 16px;
    padding: 0 var(--space-4);
    border-radius: 999px;
    background: var(--iris);
    color: var(--paper);
    font: var(--text-caption);
  }
  .hint {
    position: absolute;
    top: var(--space-24);
    left: 50%;
    transform: translateX(-50%);
    background: var(--notch);
    padding: var(--space-8) var(--space-14);
    border-radius: 999px;
    border: 1px solid var(--line2);
    pointer-events: none;
  }
  .hint.err {
    top: 64px;
    color: var(--coral);
  }

  .annotator {
    position: fixed;
    inset: 0;
    display: flex;
    flex-direction: column;
    background: var(--notch);
    color: var(--paper);
    user-select: none;
  }
  .annotate-bar {
    display: flex;
    align-items: center;
    gap: var(--space-10);
    height: 56px;
    padding: 0 var(--space-16);
    border-bottom: 1px solid var(--line2);
    background: color-mix(in srgb, var(--notch) 94%, var(--paper));
    flex: none;
  }
  .bar-group {
    display: flex;
    align-items: center;
    gap: var(--space-6);
  }
  .spacer {
    flex: 1;
  }
  .divider {
    width: 1px;
    height: 18px;
    background: var(--line2);
  }
  .tool-btn {
    width: 32px;
    height: 28px;
    padding: 0;
    justify-content: center;
    border-radius: var(--radius-control);
    background: color-mix(in srgb, var(--paper) 6%, transparent);
    border: 1px solid transparent;
    color: var(--paper);
  }
  .tool-btn.active {
    background: color-mix(in srgb, var(--paper) 18%, transparent);
    border-color: color-mix(in srgb, var(--paper) 28%, transparent);
  }
  .tool-btn:disabled {
    opacity: 0.35;
  }
  .inks {
    gap: var(--space-8);
  }
  .ink-dot {
    width: 18px;
    height: 18px;
    padding: 0;
    border-radius: 999px;
    border: 2px solid transparent;
    cursor: pointer;
  }
  .ink-dot.selected {
    box-shadow: 0 0 0 2px var(--notch), 0 0 0 4px var(--paper);
  }
  .ink-red {
    background: var(--coral);
  }
  .ink-yellow {
    background: var(--amber);
  }
  .ink-blue {
    background: var(--sky);
  }
  .ink-white {
    background: var(--paper);
  }
  .stage {
    flex: 1;
    min-height: 0;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: var(--space-16);
  }
  .annotate-canvas {
    display: block;
    cursor: crosshair;
    border-radius: var(--radius-control);
    box-shadow: 0 0 0 1px var(--line2);
  }
</style>
