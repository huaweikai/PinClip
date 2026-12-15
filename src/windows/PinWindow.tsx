import { useEffect, useRef, useState } from "react";
import { getCurrentWindow, LogicalSize } from "@tauri-apps/api/window";
import { Copy, Check, Languages, Eye, X } from "lucide-react";
import { useI18n } from "../i18n";
import {
  closeCurrentWindow,
  copyPinImage,
  getPinData,
  translatePinImage,
  type ImagePayload,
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

  const baseSizeRef = useRef<{ w: number; h: number } | null>(null);
  const zoomTimerRef = useRef<number | null>(null);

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
        void closeCurrentWindow();
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c") {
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
  }, [windowLabel]);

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
      data-tauri-drag-region
      onWheel={handleWheel}
      onDoubleClick={() => void closeCurrentWindow()}
      style={{ opacity: semiTransparent ? 0.62 : 1 }}
      className="group relative h-full w-full cursor-move overflow-hidden rounded-md border-2 border-blue-500/80 bg-zinc-100 shadow-2xl select-none dark:bg-zinc-950"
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

      {/* Hover Action Bar */}
      <div
        onDoubleClick={(e) => e.stopPropagation()}
        className="absolute top-1.5 right-1.5 flex items-center gap-1 rounded-lg border border-zinc-200/90 bg-white/90 p-1 opacity-0 shadow-lg backdrop-blur transition group-hover:opacity-100 dark:border-zinc-700/80 dark:bg-zinc-900/90"
      >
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
