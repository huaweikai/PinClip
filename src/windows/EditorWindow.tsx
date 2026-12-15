import { useCallback, useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import {
  Square,
  ArrowUpRight,
  Pencil,
  Grid2x2,
  Type,
  Undo2,
  Redo2,
  RotateCcw,
  Copy,
  Pin,
  Download,
  Languages,
  ScanText,
  Loader2,
  X,
  Check,
} from "lucide-react";
import { OcrTextOverlay } from "../components/OcrTextOverlay";
import { useI18n } from "../i18n";
import type { TranslationKey } from "../i18n/locales/zh-CN";
import {
  closeEditorWindow,
  copyEditorPng,
  getPendingEditorImage,
  ocrEditorCurrent,
  pinEditorPng,
  saveEditorPng,
  translateEditorPng,
  type ImagePayload,
  type OcrBlock,
} from "../lib/tauri";

type ToolKind = "rect" | "arrow" | "pen" | "mosaic" | "text";
type SizePreset = "sm" | "md" | "lg";

interface Point {
  x: number;
  y: number;
}

type AnnotationOp =
  | {
      kind: "rect";
      x1: number;
      y1: number;
      x2: number;
      y2: number;
      color: string;
      strokeWidth: number;
    }
  | {
      kind: "arrow";
      x1: number;
      y1: number;
      x2: number;
      y2: number;
      color: string;
      strokeWidth: number;
    }
  | {
      kind: "pen";
      points: Point[];
      color: string;
      strokeWidth: number;
    }
  | {
      kind: "mosaic";
      cells: { gx: number; gy: number }[];
      blockSize: number;
    }
  | {
      kind: "text";
      x: number;
      y: number;
      text: string;
      color: string;
      fontSize: number;
    };

interface TextDraft {
  canvasX: number;
  canvasY: number;
  cssX: number;
  cssY: number;
  value: string;
}

const COLORS = [
  "#ef4444",
  "#f59e0b",
  "#22c55e",
  "#3b82f6",
  "#ffffff",
  "#111827",
];

const SIZE_CONFIG: Record<
  SizePreset,
  {
    stroke: number;
    mosaicBlock: number;
    mosaicRadius: number;
    font: number;
    labelKey: TranslationKey;
  }
> = {
  sm: { stroke: 3, mosaicBlock: 12, mosaicRadius: 1, font: 22, labelKey: "editor.sizeSm" },
  md: { stroke: 6, mosaicBlock: 18, mosaicRadius: 1, font: 32, labelKey: "editor.sizeMd" },
  lg: { stroke: 10, mosaicBlock: 26, mosaicRadius: 2, font: 44, labelKey: "editor.sizeLg" },
};

function drawArrow(
  ctx: CanvasRenderingContext2D,
  x1: number,
  y1: number,
  x2: number,
  y2: number,
  color: string,
  strokeWidth: number
) {
  const dx = x2 - x1;
  const dy = y2 - y1;
  const len = Math.hypot(dx, dy);
  if (len < 2) return;

  const angle = Math.atan2(dy, dx);
  const headLen = Math.max(strokeWidth * 3.6, 16);
  const headAngle = Math.PI / 6;

  ctx.save();
  ctx.strokeStyle = color;
  ctx.fillStyle = color;
  ctx.lineWidth = strokeWidth;
  ctx.lineCap = "round";

  const shaftEndX = x2 - Math.cos(angle) * (headLen * 0.65);
  const shaftEndY = y2 - Math.sin(angle) * (headLen * 0.65);

  ctx.beginPath();
  ctx.moveTo(x1, y1);
  ctx.lineTo(shaftEndX, shaftEndY);
  ctx.stroke();

  ctx.beginPath();
  ctx.moveTo(x2, y2);
  ctx.lineTo(
    x2 - headLen * Math.cos(angle - headAngle),
    y2 - headLen * Math.sin(angle - headAngle)
  );
  ctx.lineTo(
    x2 - headLen * Math.cos(angle + headAngle),
    y2 - headLen * Math.sin(angle + headAngle)
  );
  ctx.closePath();
  ctx.fill();
  ctx.restore();
}

function drawMosaicCells(
  ctx: CanvasRenderingContext2D,
  sourceData: ImageData,
  cells: { gx: number; gy: number }[],
  blockSize: number
) {
  const { width, height, data } = sourceData;
  for (const { gx, gy } of cells) {
    const x0 = gx * blockSize;
    const y0 = gy * blockSize;
    if (x0 >= width || y0 >= height || x0 + blockSize <= 0 || y0 + blockSize <= 0) {
      continue;
    }
    const sx = Math.max(0, x0);
    const sy = Math.max(0, y0);
    const ex = Math.min(width, x0 + blockSize);
    const ey = Math.min(height, y0 + blockSize);

    let r = 0;
    let g = 0;
    let b = 0;
    let count = 0;
    const step = Math.max(1, Math.floor(blockSize / 4));
    for (let y = sy; y < ey; y += step) {
      for (let x = sx; x < ex; x += step) {
        const idx = (y * width + x) * 4;
        r += data[idx];
        g += data[idx + 1];
        b += data[idx + 2];
        count++;
      }
    }
    if (count === 0) continue;
    ctx.fillStyle = `rgb(${Math.round(r / count)}, ${Math.round(g / count)}, ${Math.round(b / count)})`;
    ctx.fillRect(sx, sy, ex - sx, ey - sy);
  }
}

export function EditorWindow() {
  const { t } = useI18n();

  const [image, setImage] = useState<ImagePayload | null>(null);
  const [tool, setTool] = useState<ToolKind>("rect");
  const [color, setColor] = useState<string>(COLORS[0]);
  const [size, setSize] = useState<SizePreset>("md");
  const [ops, setOps] = useState<AnnotationOp[]>([]);
  const [redoStack, setRedoStack] = useState<AnnotationOp[]>([]);
  const [textDraft, setTextDraft] = useState<TextDraft | null>(null);
  const [toast, setToast] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [ocrMode, setOcrMode] = useState(false);
  const [ocrLoading, setOcrLoading] = useState(false);
  const [ocrBlocks, setOcrBlocks] = useState<OcrBlock[] | null>(null);
  const [canvasBoxSize, setCanvasBoxSize] = useState<{ w: number; h: number }>({
    w: 0,
    h: 0,
  });

  const canvasRef = useRef<HTMLCanvasElement>(null);
  const baseImageRef = useRef<HTMLImageElement | null>(null);
  const sourceImageDataRef = useRef<ImageData | null>(null);
  const activeOpRef = useRef<AnnotationOp | null>(null);
  const mosaicCellSetRef = useRef<Set<string>>(new Set());
  const textInputRef = useRef<HTMLInputElement>(null);
  const textCanceledRef = useRef(false);
  const toastTimerRef = useRef<number | null>(null);

  const showToast = useCallback((msg: string) => {
    setToast(msg);
    if (toastTimerRef.current !== null) {
      window.clearTimeout(toastTimerRef.current);
    }
    toastTimerRef.current = window.setTimeout(() => {
      setToast((prev) => (prev === msg ? null : prev));
      toastTimerRef.current = null;
    }, 2200);
  }, []);

  const renderCanvas = useCallback(
    (committedOps: AnnotationOp[], previewOp: AnnotationOp | null) => {
      const canvas = canvasRef.current;
      const baseImg = baseImageRef.current;
      if (!canvas || !baseImg) return;
      const ctx = canvas.getContext("2d");
      if (!ctx) return;

      ctx.clearRect(0, 0, canvas.width, canvas.height);
      ctx.drawImage(baseImg, 0, 0, canvas.width, canvas.height);

      const allOps = previewOp ? [...committedOps, previewOp] : committedOps;
      const srcData = sourceImageDataRef.current;

      for (const op of allOps) {
        if (op.kind === "rect") {
          ctx.save();
          ctx.strokeStyle = op.color;
          ctx.lineWidth = op.strokeWidth;
          ctx.lineJoin = "round";
          ctx.strokeRect(
            Math.min(op.x1, op.x2),
            Math.min(op.y1, op.y2),
            Math.abs(op.x2 - op.x1),
            Math.abs(op.y2 - op.y1)
          );
          ctx.restore();
        } else if (op.kind === "arrow") {
          drawArrow(ctx, op.x1, op.y1, op.x2, op.y2, op.color, op.strokeWidth);
        } else if (op.kind === "pen") {
          if (op.points.length < 2) continue;
          ctx.save();
          ctx.strokeStyle = op.color;
          ctx.lineWidth = op.strokeWidth;
          ctx.lineCap = "round";
          ctx.lineJoin = "round";
          ctx.beginPath();
          ctx.moveTo(op.points[0].x, op.points[0].y);
          for (let i = 1; i < op.points.length; i++) {
            ctx.lineTo(op.points[i].x, op.points[i].y);
          }
          ctx.stroke();
          ctx.restore();
        } else if (op.kind === "mosaic" && srcData) {
          drawMosaicCells(ctx, srcData, op.cells, op.blockSize);
        } else if (op.kind === "text") {
          ctx.save();
          ctx.font = `600 ${op.fontSize}px -apple-system, BlinkMacSystemFont, "PingFang SC", "Segoe UI", sans-serif`;
          ctx.textBaseline = "top";
          ctx.lineWidth = Math.max(3, op.fontSize * 0.12);
          ctx.strokeStyle =
            op.color === "#111827"
              ? "rgba(255,255,255,0.85)"
              : "rgba(0,0,0,0.65)";
          ctx.strokeText(op.text, op.x, op.y);
          ctx.fillStyle = op.color;
          ctx.fillText(op.text, op.x, op.y);
          ctx.restore();
        }
      }
    },
    []
  );

  const loadPendingImage = useCallback(async () => {
    setOps([]);
    setRedoStack([]);
    setTextDraft(null);
    setToast(null);
    setBusy(false);
    setOcrMode(false);
    setOcrLoading(false);
    setOcrBlocks(null);
    activeOpRef.current = null;
    try {
      const payload = await getPendingEditorImage();
      setImage(payload);
    } catch (err) {
      showToast(String(err));
    }
  }, [showToast]);

  useEffect(() => {
    void loadPendingImage();
    let disposed = false;
    let unlisten: (() => void) | undefined;

    void listen("editor:ready", () => {
      void loadPendingImage();
    }).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });

    return () => {
      disposed = true;
      if (toastTimerRef.current !== null) {
        window.clearTimeout(toastTimerRef.current);
      }
      unlisten?.();
    };
  }, [loadPendingImage]);

  useEffect(() => {
    if (!image?.data_url) return;
    const img = new Image();
    img.onload = () => {
      baseImageRef.current = img;
      const canvas = canvasRef.current;
      if (!canvas) return;
      canvas.width = img.naturalWidth || image.width;
      canvas.height = img.naturalHeight || image.height;

      const off = document.createElement("canvas");
      off.width = canvas.width;
      off.height = canvas.height;
      const offCtx = off.getContext("2d");
      if (offCtx) {
        offCtx.drawImage(img, 0, 0);
        sourceImageDataRef.current = offCtx.getImageData(0, 0, off.width, off.height);
      }
      renderCanvas([], null);
    };
    img.src = image.data_url;
  }, [image, renderCanvas]);

  useEffect(() => {
    renderCanvas(ops, activeOpRef.current);
  }, [ops, renderCanvas]);

  const commitTextDraft = useCallback(() => {
    if (textCanceledRef.current) {
      textCanceledRef.current = false;
      setTextDraft(null);
      return;
    }
    if (!textDraft) return;
    const trimmed = textDraft.value.trim();
    if (trimmed) {
      const scaleFactor =
        canvasRef.current && image ? Math.max(1, canvasRef.current.width / 1000) : 1;
      const fontSize = Math.round(SIZE_CONFIG[size].font * Math.min(scaleFactor, 1.8));
      const newOp: AnnotationOp = {
        kind: "text",
        x: textDraft.canvasX,
        y: textDraft.canvasY,
        text: trimmed,
        color,
        fontSize,
      };
      setOps((prev) => [...prev, newOp]);
      setRedoStack([]);
    }
    setTextDraft(null);
  }, [textDraft, size, color, image]);

  const exportPngDataUrl = useCallback((): string | null => {
    const canvas = canvasRef.current;
    if (!canvas || canvas.width === 0 || canvas.height === 0) return null;
    renderCanvas(ops, null);
    return canvas.toDataURL("image/png");
  }, [ops, renderCanvas]);

  const handleCopy = useCallback(async () => {
    if (busy) return;
    const png = exportPngDataUrl();
    if (!png) return;
    setBusy(true);
    try {
      await copyEditorPng(png);
    } catch (err) {
      showToast(t("editor.copyFailed", { err: String(err) }));
      setBusy(false);
    }
  }, [busy, exportPngDataUrl, showToast, t]);

  const handlePin = useCallback(async () => {
    if (busy) return;
    const png = exportPngDataUrl();
    const canvas = canvasRef.current;
    if (!png || !canvas) return;
    const rect = canvas.getBoundingClientRect();
    setBusy(true);
    try {
      await pinEditorPng(png, rect.width || undefined, rect.height || undefined);
    } catch (err) {
      showToast(t("editor.pinFailed", { err: String(err) }));
      setBusy(false);
    }
  }, [busy, exportPngDataUrl, showToast, t]);

  const handleSave = useCallback(async () => {
    if (busy) return;
    const png = exportPngDataUrl();
    if (!png) return;
    setBusy(true);
    try {
      const savedPath = await saveEditorPng(png);
      const name = savedPath.split(/[\\/]/).pop() ?? savedPath;
      showToast(t("editor.savedToast", { name }));
    } catch (err) {
      showToast(t("editor.saveFailed", { err: String(err) }));
    } finally {
      setBusy(false);
    }
  }, [busy, exportPngDataUrl, showToast, t]);

  const handleTranslate = useCallback(async () => {
    if (busy) return;
    const png = exportPngDataUrl();
    if (!png) return;
    setBusy(true);
    try {
      await translateEditorPng(png);
    } catch (err) {
      showToast(t("editor.translateFailed", { err: String(err) }));
      setBusy(false);
    }
  }, [busy, exportPngDataUrl, showToast, t]);

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const syncSize = () => {
      setCanvasBoxSize({ w: canvas.clientWidth, h: canvas.clientHeight });
    };
    syncSize();
    const ro = new ResizeObserver(syncSize);
    ro.observe(canvas);
    return () => ro.disconnect();
  }, [image, ocrMode]);

  const handleToggleOcr = useCallback(async () => {
    if (!image || ocrLoading) return;
    if (ocrMode) {
      setOcrMode(false);
      window.getSelection()?.removeAllRanges();
      return;
    }
    if (ocrBlocks !== null) {
      if (ocrBlocks.length === 0) {
        showToast(t("ocr.noTextFound"));
        return;
      }
      setOcrMode(true);
      return;
    }
    setOcrLoading(true);
    try {
      const blocks = await ocrEditorCurrent();
      setOcrBlocks(blocks);
      if (blocks.length === 0) {
        showToast(t("ocr.noTextFound"));
      } else {
        setOcrMode(true);
        showToast(t("ocr.foundCount", { count: blocks.length }));
      }
    } catch (err) {
      showToast(t("ocr.failed", { err: String(err) }));
    } finally {
      setOcrLoading(false);
    }
  }, [image, ocrBlocks, ocrLoading, ocrMode, showToast, t]);

  const handleCopyAllOcrText = useCallback(async () => {
    if (!ocrBlocks || ocrBlocks.length === 0) return;
    const fullText = ocrBlocks.map((b) => b.text).join("\n");
    try {
      await navigator.clipboard.writeText(fullText);
      showToast(t("ocr.copiedAll"));
    } catch (err) {
      showToast(String(err));
    }
  }, [ocrBlocks, showToast, t]);

  const handleUndo = useCallback(() => {
    setOps((prev) => {
      if (prev.length === 0) return prev;
      const last = prev[prev.length - 1];
      setRedoStack((r) => [...r, last]);
      return prev.slice(0, -1);
    });
  }, []);

  const handleRedo = useCallback(() => {
    setRedoStack((prev) => {
      if (prev.length === 0) return prev;
      const next = prev[prev.length - 1];
      setOps((o) => [...o, next]);
      return prev.slice(0, -1);
    });
  }, []);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (textDraft) {
        if (e.key === "Escape") {
          e.preventDefault();
          textCanceledRef.current = true;
          setTextDraft(null);
        }
        return;
      }

      if (e.key === "Escape") {
        e.preventDefault();
        if (ocrMode) {
          setOcrMode(false);
          window.getSelection()?.removeAllRanges();
          return;
        }
        void closeEditorWindow();
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "z") {
        e.preventDefault();
        if (e.shiftKey) handleRedo();
        else handleUndo();
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c") {
        if (ocrMode) {
          const selected = window.getSelection()?.toString().trim() ?? "";
          if (selected) {
            e.preventDefault();
            void navigator.clipboard.writeText(selected).then(() => {
              showToast(t("ocr.copiedSelection"));
            });
            return;
          }
          if (ocrBlocks && ocrBlocks.length > 0) {
            e.preventDefault();
            void handleCopyAllOcrText();
            return;
          }
        }
        e.preventDefault();
        void handleCopy();
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
        e.preventDefault();
        void handleSave();
        return;
      }
      if (e.key === "Enter" && !ocrMode) {
        e.preventDefault();
        void handleCopy();
        return;
      }
      if (!e.metaKey && !e.ctrlKey && e.key.toLowerCase() === "o") {
        e.preventDefault();
        void handleToggleOcr();
        return;
      }
      if (!e.metaKey && !e.ctrlKey && e.key.toLowerCase() === "p") {
        e.preventDefault();
        void handlePin();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [
    textDraft,
    ocrMode,
    ocrBlocks,
    handleUndo,
    handleRedo,
    handleCopy,
    handleSave,
    handlePin,
    handleToggleOcr,
    handleCopyAllOcrText,
    showToast,
    t,
  ]);

  const getCanvasPoint = (e: React.MouseEvent<HTMLCanvasElement>): Point | null => {
    const canvas = canvasRef.current;
    if (!canvas) return null;
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return null;
    return {
      x: ((e.clientX - rect.left) / rect.width) * canvas.width,
      y: ((e.clientY - rect.top) / rect.height) * canvas.height,
    };
  };

  const addMosaicBrushCells = (pt: Point, blockSize: number, radius: number) => {
    const gx = Math.floor(pt.x / blockSize);
    const gy = Math.floor(pt.y / blockSize);
    const added: { gx: number; gy: number }[] = [];
    for (let dy = -radius; dy <= radius; dy++) {
      for (let dx = -radius; dx <= radius; dx++) {
        const cx = gx + dx;
        const cy = gy + dy;
        const key = `${cx},${cy}`;
        if (!mosaicCellSetRef.current.has(key)) {
          mosaicCellSetRef.current.add(key);
          added.push({ gx: cx, gy: cy });
        }
      }
    }
    return added;
  };

  const handleMouseDown = (e: React.MouseEvent<HTMLCanvasElement>) => {
    if (e.button !== 0 || busy) return;
    if (textDraft) {
      commitTextDraft();
      return;
    }

    const pt = getCanvasPoint(e);
    const canvas = canvasRef.current;
    if (!pt || !canvas) return;

    if (tool === "text") {
      const rect = canvas.getBoundingClientRect();
      setTextDraft({
        canvasX: pt.x,
        canvasY: pt.y,
        cssX: e.clientX - rect.left,
        cssY: e.clientY - rect.top,
        value: "",
      });
      requestAnimationFrame(() => textInputRef.current?.focus());
      return;
    }

    const cfg = SIZE_CONFIG[size];
    const scaleBoost = Math.max(1, Math.min(canvas.width / 1100, 2));
    const strokeWidth = Math.round(cfg.stroke * scaleBoost);

    if (tool === "rect") {
      activeOpRef.current = {
        kind: "rect",
        x1: pt.x,
        y1: pt.y,
        x2: pt.x,
        y2: pt.y,
        color,
        strokeWidth,
      };
    } else if (tool === "arrow") {
      activeOpRef.current = {
        kind: "arrow",
        x1: pt.x,
        y1: pt.y,
        x2: pt.x,
        y2: pt.y,
        color,
        strokeWidth,
      };
    } else if (tool === "pen") {
      activeOpRef.current = {
        kind: "pen",
        points: [pt],
        color,
        strokeWidth,
      };
    } else if (tool === "mosaic") {
      mosaicCellSetRef.current.clear();
      const blockSize = Math.round(cfg.mosaicBlock * scaleBoost);
      const initial = addMosaicBrushCells(pt, blockSize, cfg.mosaicRadius);
      activeOpRef.current = {
        kind: "mosaic",
        cells: initial,
        blockSize,
      };
    }

    renderCanvas(ops, activeOpRef.current);
  };

  const handleMouseMove = (e: React.MouseEvent<HTMLCanvasElement>) => {
    const active = activeOpRef.current;
    if (!active) return;
    const pt = getCanvasPoint(e);
    if (!pt) return;

    if (active.kind === "rect" || active.kind === "arrow") {
      active.x2 = pt.x;
      active.y2 = pt.y;
    } else if (active.kind === "pen") {
      active.points.push(pt);
    } else if (active.kind === "mosaic") {
      const cfg = SIZE_CONFIG[size];
      const added = addMosaicBrushCells(pt, active.blockSize, cfg.mosaicRadius);
      if (added.length > 0) {
        active.cells.push(...added);
      }
    }

    renderCanvas(ops, active);
  };

  const handleMouseUp = () => {
    const active = activeOpRef.current;
    if (!active) return;
    activeOpRef.current = null;

    const valid =
      active.kind === "rect" || active.kind === "arrow"
        ? Math.hypot(active.x2 - active.x1, active.y2 - active.y1) > 4
        : active.kind === "pen"
          ? active.points.length > 1
          : active.kind === "mosaic"
            ? active.cells.length > 0
            : true;

    if (valid) {
      setOps((prev) => [...prev, active]);
      setRedoStack([]);
    } else {
      renderCanvas(ops, null);
    }
  };

  const toolButtons: {
    id: ToolKind;
    labelKey: TranslationKey;
    icon: React.ReactNode;
  }[] = [
    { id: "rect", labelKey: "editor.toolRect", icon: <Square className="h-3.5 w-3.5" /> },
    { id: "arrow", labelKey: "editor.toolArrow", icon: <ArrowUpRight className="h-3.5 w-3.5" /> },
    { id: "pen", labelKey: "editor.toolPen", icon: <Pencil className="h-3.5 w-3.5" /> },
    { id: "mosaic", labelKey: "editor.toolMosaic", icon: <Grid2x2 className="h-3.5 w-3.5" /> },
    { id: "text", labelKey: "editor.toolText", icon: <Type className="h-3.5 w-3.5" /> },
  ];

  return (
    <div className="flex h-full w-full flex-col overflow-hidden rounded-xl border border-zinc-200/90 bg-white text-zinc-900 shadow-2xl dark:border-zinc-700/80 dark:bg-zinc-900 dark:text-zinc-100">
      {/* Top Toolbar */}
      <div
        data-tauri-drag-region
        className="flex flex-wrap items-center justify-between gap-2 border-b border-zinc-200/80 bg-[#eaeff7]/90 px-3 py-2 dark:border-zinc-800 dark:bg-zinc-900/95"
      >
        <div className="flex items-center gap-1">
          {toolButtons.map((btn) => (
            <button
              key={btn.id}
              type="button"
              onClick={() => {
                if (textDraft) commitTextDraft();
                if (ocrMode) setOcrMode(false);
                setTool(btn.id);
              }}
              className={`inline-flex items-center gap-1 rounded-md px-2 py-1 text-xs transition ${
                tool === btn.id && !ocrMode
                  ? "bg-blue-600 text-white"
                  : "text-zinc-700 hover:bg-zinc-200/80 dark:text-zinc-300 dark:hover:bg-zinc-800"
              }`}
              title={t(btn.labelKey)}
            >
              {btn.icon}
              <span>{t(btn.labelKey)}</span>
            </button>
          ))}

          <div className="mx-1 h-4 w-px bg-zinc-300 dark:bg-zinc-800" />

          <div className="flex items-center gap-1">
            {COLORS.map((c) => (
              <button
                key={c}
                type="button"
                onClick={() => setColor(c)}
                style={{ backgroundColor: c }}
                className={`h-4 w-4 rounded-full border transition ${
                  color === c
                    ? "scale-110 border-blue-500 ring-2 ring-blue-400/50"
                    : "border-zinc-300 dark:border-zinc-600"
                }`}
                title={c}
              />
            ))}
          </div>

          <div className="mx-1 h-4 w-px bg-zinc-300 dark:bg-zinc-800" />

          <div className="flex items-center rounded-md border border-zinc-200 bg-white/90 p-0.5 text-[11px] dark:border-zinc-800 dark:bg-zinc-950/60">
            {(["sm", "md", "lg"] as SizePreset[]).map((preset) => (
              <button
                key={preset}
                type="button"
                onClick={() => setSize(preset)}
                className={`rounded px-1.5 py-0.5 transition ${
                  size === preset
                    ? "bg-zinc-800 text-white dark:bg-zinc-700"
                    : "text-zinc-500 hover:text-zinc-900 dark:text-zinc-400 dark:hover:text-zinc-200"
                }`}
              >
                {t(SIZE_CONFIG[preset].labelKey)}
              </button>
            ))}
          </div>

          <div className="mx-1 h-4 w-px bg-zinc-300 dark:bg-zinc-800" />

          <button
            type="button"
            disabled={ops.length === 0}
            onClick={handleUndo}
            className="rounded p-1 text-zinc-600 hover:bg-zinc-200/80 disabled:opacity-35 dark:text-zinc-300 dark:hover:bg-zinc-800"
            title={t("editor.undo")}
          >
            <Undo2 className="h-3.5 w-3.5" />
          </button>
          <button
            type="button"
            disabled={redoStack.length === 0}
            onClick={handleRedo}
            className="rounded p-1 text-zinc-600 hover:bg-zinc-200/80 disabled:opacity-35 dark:text-zinc-300 dark:hover:bg-zinc-800"
            title={t("editor.redo")}
          >
            <Redo2 className="h-3.5 w-3.5" />
          </button>
          <button
            type="button"
            disabled={ops.length === 0}
            onClick={() => {
              setOps([]);
              setRedoStack([]);
            }}
            className="rounded p-1 text-zinc-600 hover:bg-zinc-200/80 disabled:opacity-35 dark:text-zinc-300 dark:hover:bg-zinc-800"
            title={t("editor.reset")}
          >
            <RotateCcw className="h-3.5 w-3.5" />
          </button>
        </div>

        <button
          type="button"
          onClick={() => void closeEditorWindow()}
          className="rounded p-1 text-zinc-500 hover:bg-zinc-200/80 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-100"
          title={t("common.closeEsc")}
        >
          <X className="h-4 w-4" />
        </button>
      </div>

      {/* Canvas Stage */}
      <div className="relative flex min-h-0 flex-1 items-center justify-center overflow-auto bg-zinc-200/60 p-4 dark:bg-zinc-950">
        {image ? (
          <div className="relative inline-block max-h-full max-w-full">
            <canvas
              ref={canvasRef}
              onMouseDown={ocrMode ? undefined : handleMouseDown}
              onMouseMove={ocrMode ? undefined : handleMouseMove}
              onMouseUp={ocrMode ? undefined : handleMouseUp}
              onMouseLeave={ocrMode ? undefined : handleMouseUp}
              className={`block max-h-[calc(100vh-130px)] max-w-full rounded border border-zinc-300/80 shadow-2xl dark:border-zinc-800 ${
                ocrMode
                  ? "cursor-text"
                  : tool === "text"
                    ? "cursor-text"
                    : "cursor-crosshair"
              }`}
            />

            {ocrMode && ocrBlocks && ocrBlocks.length > 0 && (
              <OcrTextOverlay
                blocks={ocrBlocks}
                width={canvasBoxSize.w}
                height={canvasBoxSize.h}
              />
            )}

            {textDraft && (
              <input
                ref={textInputRef}
                type="text"
                value={textDraft.value}
                onChange={(e) =>
                  setTextDraft((prev) =>
                    prev ? { ...prev, value: e.target.value } : null
                  )
                }
                onKeyDown={(e) => {
                  if (e.key === "Enter") {
                    e.preventDefault();
                    commitTextDraft();
                  } else if (e.key === "Escape") {
                    e.preventDefault();
                    textCanceledRef.current = true;
                    setTextDraft(null);
                  }
                }}
                onBlur={commitTextDraft}
                style={{
                  left: `${textDraft.cssX}px`,
                  top: `${textDraft.cssY}px`,
                  color,
                }}
                placeholder={t("editor.textPlaceholder")}
                className="absolute z-20 min-w-[120px] rounded border border-blue-500 bg-white/95 px-2 py-0.5 text-sm font-semibold shadow-lg outline-none select-text dark:border-blue-400 dark:bg-zinc-900/90"
              />
            )}
          </div>
        ) : (
          <span className="text-xs text-zinc-500">{t("editor.loading")}</span>
        )}

        {ocrMode && ocrBlocks && ocrBlocks.length > 0 && (
          <div className="absolute bottom-4 left-1/2 z-30 flex -translate-x-1/2 items-center gap-2 rounded-full border border-blue-500/35 bg-white/95 px-3 py-1.5 text-xs text-zinc-800 shadow-xl backdrop-blur dark:bg-zinc-900/95 dark:text-zinc-100">
            <ScanText className="h-3.5 w-3.5 text-blue-600 dark:text-blue-400" />
            <span>{t("ocr.selectHint", { count: ocrBlocks.length })}</span>
            <button
              type="button"
              onClick={() => void handleCopyAllOcrText()}
              className="rounded-full bg-blue-600 px-2.5 py-0.5 text-[11px] font-medium text-white hover:bg-blue-500"
            >
              {t("ocr.copyAll")}
            </button>
            <button
              type="button"
              onClick={() => {
                setOcrMode(false);
                window.getSelection()?.removeAllRanges();
              }}
              className="rounded-full border border-zinc-200 px-2 py-0.5 text-[11px] text-zinc-600 hover:bg-zinc-100 dark:border-zinc-700 dark:text-zinc-300 dark:hover:bg-zinc-800"
            >
              {t("ocr.exitSelect")}
            </button>
          </div>
        )}

        {toast && !ocrMode && (
          <div className="pointer-events-none absolute bottom-4 left-1/2 flex -translate-x-1/2 items-center gap-1.5 rounded-full border border-emerald-500/30 bg-white/95 px-3.5 py-1.5 text-xs text-emerald-700 shadow-xl dark:bg-zinc-900/95 dark:text-emerald-300">
            <Check className="h-3.5 w-3.5" />
            <span>{toast}</span>
          </div>
        )}

        {toast && ocrMode && (
          <div className="pointer-events-none absolute top-3 left-1/2 z-30 flex -translate-x-1/2 items-center gap-1.5 rounded-full border border-emerald-500/30 bg-white/95 px-3.5 py-1.5 text-xs text-emerald-700 shadow-xl dark:bg-zinc-900/95 dark:text-emerald-300">
            <Check className="h-3.5 w-3.5" />
            <span>{toast}</span>
          </div>
        )}
      </div>

      {/* Bottom Action Bar */}
      <div className="flex items-center justify-between border-t border-zinc-200/80 bg-[#f4f6fa] px-3 py-2 text-xs dark:border-zinc-800 dark:bg-zinc-900/95">
        <span className="text-[11px] text-zinc-500">
          {image ? `${image.width} × ${image.height} · ` : ""}
          {t("editor.footerHints")}
        </span>

        <div className="flex items-center gap-2">
          <button
            type="button"
            disabled={busy || ocrLoading || !image}
            onClick={() => void handleToggleOcr()}
            className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs transition disabled:opacity-40 ${
              ocrMode
                ? "border-blue-500 bg-blue-600 font-medium text-white shadow-xs"
                : "border-zinc-200 bg-white text-zinc-700 hover:bg-zinc-50 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
            }`}
            title={t("ocr.editorBtnTitle")}
          >
            {ocrLoading ? (
              <Loader2 className="h-3.5 w-3.5 animate-spin" />
            ) : (
              <ScanText
                className={`h-3.5 w-3.5 ${
                  ocrMode ? "text-white" : "text-blue-600 dark:text-blue-400"
                }`}
              />
            )}
            <span>{t("ocr.extractText")}</span>
          </button>

          <button
            type="button"
            disabled={busy || !image}
            onClick={() => void handleTranslate()}
            className="inline-flex items-center gap-1.5 rounded-lg border border-zinc-200 bg-white px-2.5 py-1.5 text-xs text-zinc-700 transition hover:bg-zinc-50 disabled:opacity-40 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
            title={t("editor.translateTitle")}
          >
            <Languages className="h-3.5 w-3.5 text-emerald-500 dark:text-emerald-400" />
            <span>{t("common.translate")}</span>
          </button>

          <button
            type="button"
            disabled={busy || !image}
            onClick={() => void handleSave()}
            className="inline-flex items-center gap-1.5 rounded-lg border border-zinc-200 bg-white px-2.5 py-1.5 text-xs text-zinc-700 transition hover:bg-zinc-50 disabled:opacity-40 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
            title={t("editor.saveTitle")}
          >
            <Download className="h-3.5 w-3.5 text-sky-500 dark:text-sky-400" />
            <span>{t("common.save")}</span>
          </button>

          <button
            type="button"
            disabled={busy || !image}
            onClick={() => void handlePin()}
            className="inline-flex items-center gap-1.5 rounded-lg border border-amber-400/50 bg-amber-50 px-3 py-1.5 text-xs font-medium text-amber-700 transition hover:bg-amber-100 disabled:opacity-40 dark:border-amber-500/40 dark:bg-amber-500/15 dark:text-amber-300 dark:hover:bg-amber-500/25"
            title={t("editor.pinTitle")}
          >
            <Pin className="h-3.5 w-3.5" />
            <span>{t("editor.pin")}</span>
          </button>

          <button
            type="button"
            disabled={busy || !image}
            onClick={() => void handleCopy()}
            className="inline-flex items-center gap-1.5 rounded-lg bg-blue-600 px-3 py-1.5 text-xs font-medium text-white shadow-xs transition hover:bg-blue-500 disabled:opacity-40"
            title={t("editor.copyTitle")}
          >
            <Copy className="h-3.5 w-3.5" />
            <span>{t("common.copy")}</span>
          </button>
        </div>
      </div>
    </div>
  );
}
