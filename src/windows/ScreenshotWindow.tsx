import { useCallback, useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { Languages, X } from "lucide-react";
import { useI18n } from "../i18n";
import {
  cancelScreenshot,
  cropAndTranslateScreenshot,
  cropScreenshotToEditor,
  getPendingScreenshot,
  type PendingCapturePayload,
} from "../lib/tauri";

interface Point {
  x: number;
  y: number;
}

export function ScreenshotWindow() {
  const { t } = useI18n();
  const [capture, setCapture] = useState<PendingCapturePayload | null>(null);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  const containerRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const dragStartRef = useRef<Point | null>(null);
  const dragCurrentRef = useRef<Point | null>(null);
  const isSubmittingRef = useRef(false);
  const rafRef = useRef<number | null>(null);

  const drawOverlay = useCallback(() => {
    rafRef.current = null;
    const canvas = canvasRef.current;
    const container = containerRef.current;
    if (!canvas || !container) return;

    const w = container.clientWidth;
    const h = container.clientHeight;
    if (w <= 0 || h <= 0) return;

    const dpr = window.devicePixelRatio || 1;
    const targetW = Math.round(w * dpr);
    const targetH = Math.round(h * dpr);
    if (canvas.width !== targetW || canvas.height !== targetH) {
      canvas.width = targetW;
      canvas.height = targetH;
    }

    const ctx = canvas.getContext("2d");
    if (!ctx) return;

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);

    // Dim full screen lightly.
    ctx.fillStyle = "rgba(0, 0, 0, 0.42)";
    ctx.fillRect(0, 0, w, h);

    const start = dragStartRef.current;
    const curr = dragCurrentRef.current;
    if (!start || !curr) return;

    const left = Math.min(start.x, curr.x);
    const top = Math.min(start.y, curr.y);
    const sw = Math.abs(curr.x - start.x);
    const sh = Math.abs(curr.y - start.y);
    if (sw < 2 || sh < 2) return;

    // Punch a crisp cutout revealing the bright captured screen underneath.
    ctx.clearRect(left, top, sw, sh);

    // Selection border
    ctx.strokeStyle = "#60a5fa";
    ctx.lineWidth = 2;
    ctx.strokeRect(left + 0.5, top + 0.5, sw - 1, sh - 1);

    // Dimension badge
    const label = `${Math.round(sw)} × ${Math.round(sh)}`;
    ctx.font = "600 11px ui-monospace, SFMono-Regular, Menlo, monospace";
    const textW = ctx.measureText(label).width;
    const pillW = textW + 14;
    const pillH = 22;
    const pillX = Math.min(left, w - pillW - 6);
    const pillY = top >= pillH + 8 ? top - pillH - 6 : top + 6;

    ctx.fillStyle = "rgba(24, 24, 27, 0.9)";
    ctx.beginPath();
    ctx.roundRect(pillX, pillY, pillW, pillH, 5);
    ctx.fill();

    ctx.fillStyle = "#f4f4f5";
    ctx.textBaseline = "middle";
    ctx.fillText(label, pillX + 7, pillY + pillH / 2);
  }, []);

  const scheduleDraw = useCallback(() => {
    if (rafRef.current === null) {
      rafRef.current = window.requestAnimationFrame(drawOverlay);
    }
  }, [drawOverlay]);

  const loadPending = useCallback(async () => {
    dragStartRef.current = null;
    dragCurrentRef.current = null;
    isSubmittingRef.current = false;
    setErrorMsg(null);
    try {
      const pending = await getPendingScreenshot();
      setCapture(pending);
    } catch (err) {
      setErrorMsg(String(err));
    }
    scheduleDraw();
  }, [scheduleDraw]);

  useEffect(() => {
    void loadPending();
    let disposed = false;
    let unlisten: (() => void) | undefined;

    void listen("screenshot:ready", () => {
      void loadPending();
    }).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });

    const onResize = () => scheduleDraw();
    window.addEventListener("resize", onResize);

    return () => {
      disposed = true;
      window.removeEventListener("resize", onResize);
      if (rafRef.current !== null) {
        window.cancelAnimationFrame(rafRef.current);
      }
      unlisten?.();
    };
  }, [loadPending, scheduleDraw]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        dragStartRef.current = null;
        dragCurrentRef.current = null;
        void cancelScreenshot();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  const handleMouseDown = (e: React.MouseEvent<HTMLDivElement>) => {
    if (isSubmittingRef.current) return;
    if (e.button === 2) {
      e.preventDefault();
      void cancelScreenshot();
      return;
    }
    if (e.button !== 0) return;
    const rect = containerRef.current?.getBoundingClientRect();
    if (!rect) return;
    const pt = { x: e.clientX - rect.left, y: e.clientY - rect.top };
    setErrorMsg(null);
    dragStartRef.current = pt;
    dragCurrentRef.current = pt;
    scheduleDraw();
  };

  const handleMouseMove = (e: React.MouseEvent<HTMLDivElement>) => {
    if (!dragStartRef.current || isSubmittingRef.current) return;
    const rect = containerRef.current?.getBoundingClientRect();
    if (!rect) return;
    dragCurrentRef.current = {
      x: Math.max(0, Math.min(rect.width, e.clientX - rect.left)),
      y: Math.max(0, Math.min(rect.height, e.clientY - rect.top)),
    };
    scheduleDraw();
  };

  const handleMouseUp = async () => {
    const start = dragStartRef.current;
    const curr = dragCurrentRef.current;
    if (!start || !curr || isSubmittingRef.current) return;

    const container = containerRef.current?.getBoundingClientRect();
    if (!container || container.width <= 0 || container.height <= 0) return;

    const left = Math.min(start.x, curr.x);
    const top = Math.min(start.y, curr.y);
    const width = Math.abs(curr.x - start.x);
    const height = Math.abs(curr.y - start.y);

    dragStartRef.current = null;
    dragCurrentRef.current = null;

    if (width < 12 || height < 12) {
      scheduleDraw();
      return;
    }

    isSubmittingRef.current = true;
    const normalized = {
      x: left / container.width,
      y: top / container.height,
      width: width / container.width,
      height: height / container.height,
    };
    try {
      if (capture?.mode === "annotate") {
        await cropScreenshotToEditor(normalized);
      } else {
        await cropAndTranslateScreenshot(normalized);
      }
    } catch (err) {
      isSubmittingRef.current = false;
      setErrorMsg(String(err));
      scheduleDraw();
    }
  };

  return (
    <div
      ref={containerRef}
      onMouseDown={handleMouseDown}
      onMouseMove={handleMouseMove}
      onMouseUp={() => void handleMouseUp()}
      onContextMenu={(e) => {
        e.preventDefault();
        if (!isSubmittingRef.current) void cancelScreenshot();
      }}
      className="relative h-full w-full cursor-crosshair overflow-hidden bg-black select-none"
    >
      {capture?.data_url && (
        <img
          src={capture.data_url}
          alt="captured screen"
          draggable={false}
          onLoad={scheduleDraw}
          className="pointer-events-none h-full w-full object-fill"
        />
      )}

      {/* High-FPS hardware-accelerated Canvas selection overlay */}
      <canvas
        ref={canvasRef}
        className="pointer-events-none absolute inset-0 h-full w-full"
      />

      {/* Top instruction badge */}
      <div className="pointer-events-none absolute top-5 left-1/2 flex -translate-x-1/2 items-center gap-2 rounded-full border border-zinc-700/80 bg-zinc-900/90 px-4 py-1.5 text-xs text-zinc-100 shadow-xl">
        <Languages className="h-3.5 w-3.5 text-blue-400" />
        <span>{t("screenshot.instruction")}</span>
      </div>

      {/* Error banner */}
      {errorMsg && (
        <div className="absolute bottom-8 left-1/2 flex -translate-x-1/2 items-center gap-3 rounded-xl border border-red-500/40 bg-zinc-900/95 px-4 py-2.5 text-xs text-red-300 shadow-2xl">
          <span>{errorMsg}</span>
          <button
            type="button"
            onClick={() => void cancelScreenshot()}
            className="rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100"
          >
            <X className="h-3.5 w-3.5" />
          </button>
        </div>
      )}
    </div>
  );
}
