// Screen region annotation geometry & Canvas2D renderer matching macOS `CaptureAnnotationView`
// (`apps/macos/Services/ScreenPart.swift`): arrows, rounded boxes, and freehand pen marks stored in
// normalized (0..1) image proportions so preview and full-DPI export stay identical.

export type AnnotateTool = "arrow" | "box" | "pen";
export type AnnotateInkId = "red" | "yellow" | "blue" | "white";

export interface AnnotateInk {
  id: AnnotateInkId;
  /** Exact RGB matching macOS `CaptureAnnotationView.colors` (used only by Canvas2D). */
  css: string;
  /** CSS class backed by theme variables (`var(--coral)`, `var(--amber)`, `var(--sky)`, `var(--paper)`). */
  tokenClass: string;
}

export interface Point {
  x: number;
  y: number;
}

export interface AnnotationMark {
  tool: AnnotateTool;
  color: AnnotateInkId;
  /** Normalized coordinates (0..1) within the cropped capture: (0,0) top-left, (1,1) bottom-right. */
  points: Point[];
}

export interface CropFraction {
  x: number;
  y: number;
  w: number;
  h: number;
}

export const ANNOTATE_INKS: AnnotateInk[] = [
  { id: "red", css: "rgb(255, 69, 59)", tokenClass: "ink-red" },
  { id: "yellow", css: "rgb(255, 204, 0)", tokenClass: "ink-yellow" },
  { id: "blue", css: "rgb(59, 158, 255)", tokenClass: "ink-blue" },
  { id: "white", css: "rgb(255, 255, 255)", tokenClass: "ink-white" },
];

export function clamp01(value: number): number {
  if (!Number.isFinite(value)) return 0;
  return Math.min(1, Math.max(0, value));
}

export function inkColor(id: AnnotateInkId): string {
  return ANNOTATE_INKS.find((i) => i.id === id)?.css ?? ANNOTATE_INKS[0].css;
}

/** Aspect-preserving fit of an image inside a container box (matches macOS `CaptureAnnotationView.fitted`). */
export function fittedSize(imageW: number, imageH: number, boxW: number, boxH: number): { width: number; height: number } {
  if (imageW <= 0 || imageH <= 0 || boxW <= 0 || boxH <= 0) {
    return { width: Math.max(0, boxW), height: Math.max(0, boxH) };
  }
  const scale = Math.min(boxW / imageW, boxH / imageH);
  return { width: imageW * scale, height: imageH * scale };
}

/** Computes the two arrowhead wing tips from `a` to `b`, or `null` if the shaft is too short. */
export function arrowWings(a: Point, b: Point, head: number): [Point, Point] | null {
  const dx = b.x - a.x;
  const dy = b.y - a.y;
  if (Math.hypot(dx, dy) <= head * 0.5) return null;
  const angle = Math.atan2(dy, dx);
  const spread = Math.PI / 7;
  const leftAngle = angle + Math.PI - spread;
  const rightAngle = angle + Math.PI + spread;
  return [
    { x: b.x + Math.cos(leftAngle) * head, y: b.y + Math.sin(leftAngle) * head },
    { x: b.x + Math.cos(rightAngle) * head, y: b.y + Math.sin(rightAngle) * head },
  ];
}

/** Traces a rounded rectangle path without relying on `CanvasRenderingContext2D.roundRect` availability. */
function roundedRectPath(ctx: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, radius: number) {
  const r = Math.min(radius, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.lineTo(x + w - r, y);
  ctx.quadraticCurveTo(x + w, y, x + w, y + r);
  ctx.lineTo(x + w, y + h - r);
  ctx.quadraticCurveTo(x + w, y + h, x + w - r, y + h);
  ctx.lineTo(x + r, y + h);
  ctx.quadraticCurveTo(x, y + h, x, y + h - r);
  ctx.lineTo(x, y + r);
  ctx.quadraticCurveTo(x, y, x + r, y);
  ctx.closePath();
}

/** Draws a single annotation mark on a Canvas2D context of `(width, height)` in y-down pixels. */
export function drawMark(ctx: CanvasRenderingContext2D, mark: AnnotationMark, width: number, height: number, lineWidth: number) {
  if (mark.points.length === 0) return;
  const pts = mark.points.map((p) => ({ x: p.x * width, y: p.y * height }));
  const first = pts[0];
  const last = pts[pts.length - 1];

  ctx.save();
  ctx.strokeStyle = inkColor(mark.color);
  ctx.lineWidth = lineWidth;
  ctx.lineCap = "round";
  ctx.lineJoin = "round";

  if (mark.tool === "pen") {
    ctx.beginPath();
    ctx.moveTo(first.x, first.y);
    if (pts.length === 1) {
      ctx.lineTo(first.x + 0.1, first.y + 0.1);
    } else {
      for (let i = 1; i < pts.length; i++) {
        ctx.lineTo(pts[i].x, pts[i].y);
      }
    }
    ctx.stroke();
  } else if (mark.tool === "box") {
    const x = Math.min(first.x, last.x);
    const y = Math.min(first.y, last.y);
    const w = Math.abs(last.x - first.x);
    const h = Math.abs(last.y - first.y);
    roundedRectPath(ctx, x, y, w, h, lineWidth * 1.5);
    ctx.stroke();
  } else if (mark.tool === "arrow") {
    ctx.beginPath();
    ctx.moveTo(first.x, first.y);
    ctx.lineTo(last.x, last.y);
    const wings = arrowWings(first, last, lineWidth * 5);
    if (wings) {
      for (const tip of wings) {
        ctx.moveTo(last.x, last.y);
        ctx.lineTo(tip.x, tip.y);
      }
    }
    ctx.stroke();
  }

  ctx.restore();
}

/** Computes exact pixel crop bounds inside a native image of `(naturalW, naturalH)`. */
export function cropPixels(naturalW: number, naturalH: number, crop: CropFraction): { sx: number; sy: number; sw: number; sh: number } {
  const sx = Math.floor(clamp01(crop.x) * naturalW);
  const sy = Math.floor(clamp01(crop.y) * naturalH);
  const sw = Math.max(1, Math.min(naturalW - sx, Math.round(clamp01(crop.w) * naturalW)));
  const sh = Math.max(1, Math.min(naturalH - sy, Math.round(clamp01(crop.h) * naturalH)));
  return { sx, sy, sw, sh };
}

/** Renders the cropped capture plus all marks at the capture's full native resolution as a PNG data URL. */
export function renderAnnotatedCrop(img: HTMLImageElement, crop: CropFraction, marks: AnnotationMark[]): string {
  const { sx, sy, sw, sh } = cropPixels(img.naturalWidth, img.naturalHeight, crop);
  const canvas = document.createElement("canvas");
  canvas.width = sw;
  canvas.height = sh;
  const ctx = canvas.getContext("2d");
  if (!ctx) throw new Error("Canvas 2D context unavailable.");
  ctx.drawImage(img, sx, sy, sw, sh, 0, 0, sw, sh);
  const lineWidth = Math.max(3, sw / 300);
  for (const mark of marks) {
    drawMark(ctx, mark, sw, sh, lineWidth);
  }
  return canvas.toDataURL("image/png");
}
