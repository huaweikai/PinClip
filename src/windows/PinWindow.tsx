import { useCallback, useEffect, useRef, useState } from "react";
import { getCurrentWindow, LogicalSize } from "@tauri-apps/api/window";
import { Copy, Check, Languages, Eye, ScanText, Loader2, X } from "lucide-react";
import { OcrTextOverlay } from "../components/OcrTextOverlay";
import { useI18n } from "../i18n";
import {
  closeCurrentWindow,
  copyPinImage,
  getPinData,
  ocrPinWindow,
  translatePinImage,
  type ImagePayload,
  type OcrBlock,
} from "../lib/tauri";

interface PinWindowProps {
  windowLabel: string;
}

const MIN_SCALE = 0.25;
const MAX_SCALE = 3.0;

export function PinWindow({ windowLabel }: PinWindowProps) {
  const { t } = useI18n();

  const [data, setData] = useState<ImagePayload | null>(null);
  const [scale, setScale] = useState(1);
  const [semiTransparent, setSemiTransparent] = useState(false);
  const [copied, setCopied] = useState(false);
  const [zoomBadge, setZoomBadge] = useState<string | null>(null);
  const [ocrMode, setOcrMode] = useState(false);
  const [ocrLoading, setOcrLoading] = useState(false);
  const [ocrBlocks, setOcrBlocks] = useState<OcrBlock[] | null>(null);
  const [stageSize, setStageSize] = useState<{ w: number; h: number }>({ w: 0, h: 0 });

  const stageRef = useRef<HTMLDivElement>(null);
  const baseSizeRef = useRef<{ w: number; h: number } | null>(null);
  const zoomTimerRef = useRef<number | null>(null);

  const showTransientBadge = useCallback((text: string) => {
    setZoomBadge(text);
    if (zoomTimerRef.current !== null) {
      window.clearTimeout(zoomTimerRef.current);
    }
    zoomTimerRef.current = window.setTimeout(() => {
      setZoomBadge(null);
      zoomTimerRef.current = null;
    }, 1400);
  }, []);

  const handleToggleOcr = useCallback(async () => {
    if (ocrLoading) return;
    if (ocrMode) {
      setOcrMode(false);
      window.getSelection()?.removeAllRanges();
      return;
    }
    if (ocrBlocks !== null) {
      if (ocrBlocks.length === 0) {
        showTransientBadge(t("ocr.noTextFound"));
        return;
      }
      setOcrMode(true);
      return;
    }
    setOcrLoading(true);
    try {
      const blocks = await ocrPinWindow(windowLabel);
      setOcrBlocks(blocks);
      if (blocks.length === 0) {
        showTransientBadge(t("ocr.noTextFound"));
      } else {
        setOcrMode(true);
        showTransientBadge(t("ocr.foundCount", { count: blocks.length }));
      }
    } catch (err) {
      showTransientBadge(t("ocr.failed", { err: String(err) }));
    } finally {
      setOcrLoading(false);
    }
  }, [ocrBlocks, ocrLoading, ocrMode, showTransientBadge, t, windowLabel]);

  useEffect(() => {
    const el = stageRef.current;
    if (!el) return;
    const sync = () => setStageSize({ w: el.clientWidth, h: el.clientHeight });
    sync();
    const ro = new ResizeObserver(sync);
    ro.observe(el);
    return () => ro.disconnect();
  }, [data, ocrMode]);

  useEffect(() => {
    void getPinData(windowLabel)
      .then((payload) => {
        setData(payload);
        if (!baseSizeRef.current && window.innerWidth > 0 && window.innerHeight > 0) {
          baseSizeRef.current = {
            w: window.innerWidth,
            h: window.innerHeight,
          };
        }
      })
      .catch((err) => {
        console.error("Failed to load pin data:", err);
      });
  }, [windowLabel]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        if (ocrMode) {
          setOcrMode(false);
          window.getSelection()?.removeAllRanges();
          return;
        }
        void closeCurrentWindow();
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c") {
        if (ocrMode) {
          const selected = window.getSelection()?.toString().trim() ?? "";
          if (selected) {
            e.preventDefault();
            void navigator.clipboard.writeText(selected).then(() => {
              showTransientBadge(t("ocr.copiedSelection"));
            });
            return;
          }
          if (ocrBlocks && ocrBlocks.length > 0) {
            e.preventDefault();
            void navigator.clipboard
              .writeText(ocrBlocks.map((b) => b.text).join("\n"))
              .then(() => {
                showTransientBadge(t("ocr.copiedAll"));
              });
            return;
          }
        }
        e.preventDefault();
        void copyPinImage(windowLabel).then(() => {
          setCopied(true);
          window.setTimeout(() => setCopied(false), 1200);
        });
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      if (zoomTimerRef.current !== null) {
        window.clearTimeout(zoomTimerRef.current);
      }
    };
  }, [ocrBlocks, ocrMode, showTransientBadge, t, windowLabel]);

  const handleWheel = (e: React.WheelEvent<HTMLDivElement>) => {
    e.preventDefault();
    if (!baseSizeRef.current) {
      baseSizeRef.current = {
        w: window.innerWidth || 400,
        h: window.innerHeight || 300,
      };
    }

    const factor = e.deltaY < 0 ? 1.08 : 0.92;
    const nextScale = Math.max(MIN_SCALE, Math.min(MAX_SCALE, scale * factor));
    setScale(nextScale);

    const nextW = Math.max(80, Math.round(baseSizeRef.current.w * nextScale));
    const nextH = Math.max(60, Math.round(baseSizeRef.current.h * nextScale));
    void getCurrentWindow()
      .setSize(new LogicalSize(nextW, nextH))
      .catch(() => {});

    setZoomBadge(`${Math.round(nextScale * 100)}%`);
    if (zoomTimerRef.current !== null) {
      window.clearTimeout(zoomTimerRef.current);
    }
    zoomTimerRef.current = window.setTimeout(() => {
      setZoomBadge(null);
      zoomTimerRef.current = null;
    }, 900);
  };

  return (
    <div
      ref={stageRef}
      data-tauri-drag-region={ocrMode ? undefined : true}
      onWheel={handleWheel}
      onDoubleClick={ocrMode ? undefined : () => void closeCurrentWindow()}
      style={{ opacity: semiTransparent ? 0.62 : 1 }}
      className={`group relative h-full w-full overflow-hidden rounded-md border-2 border-blue-500/80 bg-zinc-100 shadow-2xl dark:bg-zinc-950 ${
        ocrMode ? "cursor-text select-text" : "cursor-move select-none"
      }`}
    >
      {data?.data_url ? (
        <img
          src={data.data_url}
          alt="pinned screenshot"
          draggable={false}
          className="pointer-events-none h-full w-full object-fill"
        />
      ) : (
        <div className="pointer-events-none flex h-full w-full items-center justify-center text-xs text-zinc-500 dark:text-zinc-400">
          {t("pin.loading")}
        </div>
      )}

      {ocrMode && ocrBlocks && ocrBlocks.length > 0 && (
        <OcrTextOverlay
          blocks={ocrBlocks}
          width={stageSize.w}
          height={stageSize.h}
        />
      )}

      {/* Hover Action Bar */}
      <div
        onDoubleClick={(e) => e.stopPropagation()}
        className={`absolute top-1.5 right-1.5 z-30 flex items-center gap-1 rounded-lg border border-zinc-200/90 bg-white/90 p-1 shadow-lg backdrop-blur transition dark:border-zinc-700/80 dark:bg-zinc-900/90 ${
          ocrMode ? "opacity-100" : "opacity-0 group-hover:opacity-100"
        }`}
      >
        <button
          type="button"
          onClick={() => void handleToggleOcr()}
          disabled={ocrLoading}
          className={`rounded p-1 transition ${
            ocrMode
              ? "bg-blue-600 text-white"
              : "text-zinc-700 hover:bg-zinc-100 dark:text-zinc-300 dark:hover:bg-zinc-800"
          }`}
          title={t("ocr.extractText")}
        >
          {ocrLoading ? (
            <Loader2 className="h-3.5 w-3.5 animate-spin" />
          ) : (
            <ScanText className="h-3.5 w-3.5" />
          )}
        </button>
        <button
          type="button"
          onClick={() => setSemiTransparent((v) => !v)}
          className={`rounded p-1 transition ${
            semiTransparent
              ? "bg-blue-600 text-white"
              : "text-zinc-700 hover:bg-zinc-100 dark:text-zinc-300 dark:hover:bg-zinc-800"
          }`}
          title={t("pin.opacityTitle")}
        >
          <Eye className="h-3.5 w-3.5" />
        </button>

        <button
          type="button"
          onClick={() =>
            void copyPinImage(windowLabel).then(() => {
              setCopied(true);
              window.setTimeout(() => setCopied(false), 1200);
            })
          }
          className="rounded p-1 text-zinc-700 transition hover:bg-zinc-100 dark:text-zinc-300 dark:hover:bg-zinc-800"
          title={t("pin.copyTitle")}
        >
          {copied ? (
            <Check className="h-3.5 w-3.5 text-emerald-500 dark:text-emerald-400" />
          ) : (
            <Copy className="h-3.5 w-3.5" />
          )}
        </button>

        <button
          type="button"
          onClick={() => void translatePinImage(windowLabel)}
          className="rounded p-1 text-zinc-700 transition hover:bg-zinc-100 hover:text-emerald-600 dark:text-zinc-300 dark:hover:bg-zinc-800 dark:hover:text-emerald-400"
          title={t("pin.translateTitle")}
        >
          <Languages className="h-3.5 w-3.5" />
        </button>

        <button
          type="button"
          onClick={() => void closeCurrentWindow()}
          className="rounded p-1 text-zinc-700 transition hover:bg-red-600 hover:text-white dark:text-zinc-300 dark:hover:bg-red-600/80"
          title={t("pin.closeTitle")}
        >
          <X className="h-3.5 w-3.5" />
        </button>
      </div>

      {/* Transient Zoom Percentage Indicator */}
      {zoomBadge && (
        <div className="pointer-events-none absolute bottom-2 left-1/2 -translate-x-1/2 rounded-full bg-zinc-900/90 px-2.5 py-0.5 font-mono text-[11px] text-zinc-100 shadow">
          {zoomBadge}
        </div>
      )}
    </div>
  );
}
