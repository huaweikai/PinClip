import { useCallback, useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import {
  Languages,
  X,
  Copy,
  Check,
  ScanText,
  Settings,
  Loader2,
  Eye,
  Columns2,
  Layers,
  ArrowRightLeft,
  ChevronDown,
} from "lucide-react";
import { OcrTextOverlay } from "../components/OcrTextOverlay";
import { useI18n } from "../i18n";
import type { TranslationKey } from "../i18n/locales/zh-CN";
import {
  closeCurrentWindow,
  listTranslatorPlugins,
  openWindow,
  retranslateImageBlocks,
  startScreenshotCapture,
  takePendingTranslate,
  translateText,
  type ImageTranslateResult,
  type TranslatedBlock,
  type TranslatorPluginView,
} from "../lib/tauri";

const TARGET_LANGS: { value: string; labelKey: TranslationKey }[] = [
  { value: "auto", labelKey: "translate.langAuto" },
  { value: "zh-CN", labelKey: "translate.langZh" },
  { value: "en", labelKey: "translate.langEn" },
  { value: "ja", labelKey: "translate.langJa" },
  { value: "ko", labelKey: "translate.langKo" },
];

type WindowMode = "text" | "image";
type ImageViewMode = "overlay" | "original" | "bilingual";

export function TranslateWindow() {
  const { t, localizePlugin } = useI18n();

  const [plugins, setPlugins] = useState<TranslatorPluginView[]>([]);
  const [activePlugin, setActivePlugin] = useState("");
  const [targetLang, setTargetLang] = useState("auto");
  const [mode, setMode] = useState<WindowMode>("text");

  const [sourceText, setSourceText] = useState("");
  const [translatedText, setTranslatedText] = useState("");
  const [detectedLang, setDetectedLang] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);

  const [imageResult, setImageResult] = useState<ImageTranslateResult | null>(null);
  const [imageTranslating, setImageTranslating] = useState(false);
  const [imageViewMode, setImageViewMode] = useState<ImageViewMode>("overlay");
  const [hoveredBlock, setHoveredBlock] = useState<TranslatedBlock | null>(null);
  const [imgRenderSize, setImgRenderSize] = useState<{ w: number; h: number }>({
    w: 0,
    h: 0,
  });

  const textareaRef = useRef<HTMLTextAreaElement>(null);
  const imgContainerRef = useRef<HTMLDivElement>(null);
  const activePluginRef = useRef(activePlugin);
  const targetLangRef = useRef(targetLang);
  const activeImageJobRef = useRef<number>(0);
  const textReqSeqRef = useRef<number>(0);
  const imageRetranslateSeqRef = useRef<number>(0);
  activePluginRef.current = activePlugin;
  targetLangRef.current = targetLang;

  const refreshPluginsAndSettings = useCallback(async () => {
    try {
      const allPlugins = await listTranslatorPlugins();
      const enabledPlugins = allPlugins.filter((p) => p.enabled);
      const visible = enabledPlugins.length > 0 ? enabledPlugins : allPlugins;
      setPlugins(visible);

      const preferred = visible.find((p) => p.is_default) ?? visible[0];
      if (preferred) {
        activePluginRef.current = preferred.id;
        setActivePlugin(preferred.id);
      }
    } catch {
      // Fallback for plain browser preview
    }
  }, []);

  const runTranslate = useCallback(
    async (text: string, providerOverride?: string, targetOverride?: string) => {
      const seq = ++textReqSeqRef.current;
      const trimmed = text.trim();
      if (!trimmed) {
        setTranslatedText("");
        setDetectedLang(null);
        setErrorMsg(null);
        setLoading(false);
        return;
      }
      setLoading(true);
      setErrorMsg(null);
      try {
        const chosenProvider = (providerOverride ?? activePluginRef.current).trim();
        const res = await translateText({
          text: trimmed,
          provider_id: chosenProvider || undefined,
          target_lang: targetOverride ?? targetLangRef.current,
        });
        if (seq !== textReqSeqRef.current) return;
        if (!activePluginRef.current && res.provider_id) {
          activePluginRef.current = res.provider_id;
          setActivePlugin(res.provider_id);
        }
        setTranslatedText(res.translated_text);
        setDetectedLang(res.detected_source_lang);
      } catch (err) {
        if (seq !== textReqSeqRef.current) return;
        setErrorMsg(String(err));
      } finally {
        if (seq === textReqSeqRef.current) {
          setLoading(false);
        }
      }
    },
    []
  );

  const runRetranslateImage = useCallback(
    async (
      current: ImageTranslateResult,
      providerOverride?: string,
      targetOverride?: string
    ) => {
      if (current.blocks.length === 0) return;
      const seq = ++imageRetranslateSeqRef.current;
      setImageTranslating(true);
      setErrorMsg(null);
      try {
        const chosenProvider = (providerOverride ?? activePluginRef.current).trim();
        const [updatedBlocks, providerId, detected, resolvedTarget] =
          await retranslateImageBlocks(
            current.blocks,
            chosenProvider || undefined,
            targetOverride ?? targetLangRef.current
          );
        if (seq !== imageRetranslateSeqRef.current) return;
        setImageResult((prev) =>
          prev
            ? {
                ...prev,
                blocks: updatedBlocks,
                provider_id: providerId,
                detected_source_lang: detected,
                resolved_target_lang: resolvedTarget,
              }
            : prev
        );
        setTranslatedText(updatedBlocks.map((b) => b.translated).join("\n"));
        setDetectedLang(detected);
      } catch (err) {
        if (seq !== imageRetranslateSeqRef.current) return;
        setErrorMsg(String(err));
      } finally {
        if (seq === imageRetranslateSeqRef.current) {
          setImageTranslating(false);
        }
      }
    },
    []
  );

  const consumePending = useCallback(async () => {
    try {
      const payload = await takePendingTranslate();
      if (!payload) return;
      if (payload.kind === "text") {
        setMode("text");
        setSourceText(payload.text);
        setErrorMsg(null);
        void runTranslate(payload.text);
      } else if (payload.kind === "image_loading") {
        activeImageJobRef.current = payload.job_id;
        setMode("image");
        setImageViewMode("overlay");
        setHoveredBlock(null);
        setErrorMsg(null);
        setImageTranslating(true);
        setImageResult({
          image_data_url: payload.image_data_url,
          image_width: payload.image_width,
          image_height: payload.image_height,
          provider_id: activePluginRef.current,
          detected_source_lang: null,
          resolved_target_lang: targetLangRef.current,
          blocks: [],
        });
      } else if (payload.kind === "image") {
        if (payload.job_id < activeImageJobRef.current) return;
        activeImageJobRef.current = payload.job_id;
        setMode("image");
        setImageTranslating(false);
        setImageResult(payload.result);
        if (payload.result.provider_id) {
          activePluginRef.current = payload.result.provider_id;
          setActivePlugin(payload.result.provider_id);
        }
        setHoveredBlock(null);
        setErrorMsg(null);
        setSourceText(payload.result.blocks.map((b) => b.original).join("\n"));
        setTranslatedText(payload.result.blocks.map((b) => b.translated).join("\n"));
        setDetectedLang(payload.result.detected_source_lang);
      } else if (payload.kind === "image_error") {
        if (payload.job_id < activeImageJobRef.current) return;
        setImageTranslating(false);
        setErrorMsg(payload.message);
      } else if (payload.kind === "error") {
        setImageTranslating(false);
        setErrorMsg(payload.message);
      }
    } catch {
      // ignore
    }
  }, [runTranslate]);

  useEffect(() => {
    void refreshPluginsAndSettings().then(() => consumePending());

    let disposed = false;
    let unlistenPending: (() => void) | undefined;
    let unlistenSettings: (() => void) | undefined;

    void listen("translate:pending", () => {
      void consumePending();
    }).then((fn) => {
      if (disposed) fn();
      else unlistenPending = fn;
    });

    void listen("translate:plugins-changed", () => {
      void listTranslatorPlugins()
        .then((allPlugins) => {
          const enabledPlugins = allPlugins.filter((p) => p.enabled);
          const visible = enabledPlugins.length > 0 ? enabledPlugins : allPlugins;
          setPlugins(visible);
          const preferred = visible.find((p) => p.is_default) ?? visible[0];
          if (preferred) {
            activePluginRef.current = preferred.id;
            setActivePlugin(preferred.id);
          }
        })
        .catch(() => {});
    }).then((fn) => {
      if (disposed) fn();
      else unlistenSettings = fn;
    });

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        void closeCurrentWindow();
      }
    };
    window.addEventListener("keydown", onKeyDown);

    return () => {
      disposed = true;
      window.removeEventListener("keydown", onKeyDown);
      unlistenPending?.();
      unlistenSettings?.();
    };
  }, [refreshPluginsAndSettings, consumePending]);

  useEffect(() => {
    const el = imgContainerRef.current;
    if (!el) return;
    const updateSize = () => {
      setImgRenderSize({ w: el.clientWidth, h: el.clientHeight });
    };
    updateSize();
    const ro = new ResizeObserver(updateSize);
    ro.observe(el);
    return () => ro.disconnect();
  }, [imageResult, mode, imageViewMode]);

  const copyToClipboard = async (text: string, key: string) => {
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
      setCopiedKey(key);
      window.setTimeout(() => setCopiedKey(null), 1500);
    } catch {
      // ignore
    }
  };

  const handleStartScreenshotTranslate = async () => {
    setErrorMsg(null);
    try {
      await startScreenshotCapture("translate");
    } catch (err) {
      setErrorMsg(String(err));
    }
  };

  return (
    <div className="flex h-full w-full flex-col overflow-hidden rounded-xl border border-zinc-200/90 bg-[#f4f6fa] text-zinc-900 shadow-2xl dark:border-zinc-700/80 dark:bg-zinc-900/95 dark:text-zinc-100">
      {/* Header */}
      <div
        data-tauri-drag-region
        className="flex items-center justify-between gap-2 border-b border-zinc-200/80 bg-[#eaeff7]/90 px-3 py-2 dark:border-zinc-800 dark:bg-transparent"
      >
        <div className="flex items-center gap-2">
          <Languages className="h-4 w-4 text-blue-600 dark:text-blue-400" />
          <span className="text-xs font-semibold text-zinc-900 dark:text-zinc-100">
            {t("translate.title")}
          </span>

          {imageResult && (
            <div className="ml-1 flex rounded-md border border-zinc-200 bg-white/80 p-0.5 text-[11px] dark:border-zinc-700/80 dark:bg-zinc-950/60">
              <button
                type="button"
                onClick={() => setMode("image")}
                className={`rounded px-2 py-0.5 transition ${
                  mode === "image"
                    ? "bg-blue-600 text-white"
                    : "text-zinc-500 hover:text-zinc-900 dark:text-zinc-400 dark:hover:text-zinc-200"
                }`}
              >
                {t("translate.modeImage")}
              </button>
              <button
                type="button"
                onClick={() => setMode("text")}
                className={`rounded px-2 py-0.5 transition ${
                  mode === "text"
                    ? "bg-blue-600 text-white"
                    : "text-zinc-500 hover:text-zinc-900 dark:text-zinc-400 dark:hover:text-zinc-200"
                }`}
              >
                {t("translate.modeText")}
              </button>
            </div>
          )}
        </div>

        <div className="flex items-center gap-1.5">
          <div className="relative">
            <select
              value={activePlugin}
              onChange={(e) => {
                const next = e.target.value;
                setActivePlugin(next);
                if (mode === "text" && sourceText.trim()) {
                  void runTranslate(sourceText, next, targetLang);
                } else if (
                  mode === "image" &&
                  imageResult &&
                  !imageTranslating &&
                  imageResult.blocks.length > 0
                ) {
                  void runRetranslateImage(imageResult, next, targetLang);
                }
              }}
              className="h-7 appearance-none rounded-md border border-zinc-200 bg-white pr-6 pl-2 text-[11px] text-zinc-800 outline-none transition hover:border-zinc-300 focus:border-blue-500 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:border-zinc-600"
              title={t("translate.switchEngine")}
            >
              {plugins.map((p) => {
                const loc = localizePlugin(p);
                return (
                  <option key={p.id} value={p.id}>
                    {loc.name}
                    {!p.configured ? ` (${t("translate.unconfigured")})` : ""}
                  </option>
                );
              })}
            </select>
            <ChevronDown className="pointer-events-none absolute top-1/2 right-1.5 h-3 w-3 -translate-y-1/2 text-zinc-400 dark:text-zinc-500" />
          </div>

          <div className="relative">
            <select
              value={targetLang}
              onChange={(e) => {
                const next = e.target.value;
                setTargetLang(next);
                if (mode === "text" && sourceText.trim()) {
                  void runTranslate(sourceText, activePlugin, next);
                } else if (
                  mode === "image" &&
                  imageResult &&
                  !imageTranslating &&
                  imageResult.blocks.length > 0
                ) {
                  void runRetranslateImage(imageResult, activePlugin, next);
                }
              }}
              className="h-7 appearance-none rounded-md border border-zinc-200 bg-white pr-6 pl-2 text-[11px] text-zinc-800 outline-none transition hover:border-zinc-300 focus:border-blue-500 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:border-zinc-600"
              title={t("translate.targetLang")}
            >
              {TARGET_LANGS.map((l) => (
                <option key={l.value} value={l.value}>
                  {t(l.labelKey)}
                </option>
              ))}
            </select>
            <ChevronDown className="pointer-events-none absolute top-1/2 right-1.5 h-3 w-3 -translate-y-1/2 text-zinc-400 dark:text-zinc-500" />
          </div>

          <button
            type="button"
            onClick={() => void handleStartScreenshotTranslate()}
            className="inline-flex h-7 items-center gap-1 rounded-md border border-zinc-200 bg-white px-2 text-[11px] text-zinc-800 hover:border-blue-500/60 hover:bg-zinc-50 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
            title={t("translate.screenshotTranslate")}
          >
            <ScanText className="h-3.5 w-3.5 text-amber-500 dark:text-amber-400" />
            <span>{t("translate.screenshotTranslate")}</span>
          </button>

          <button
            type="button"
            onClick={() => void openWindow("settings")}
            className="rounded p-1 text-zinc-500 hover:bg-zinc-200/70 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
            title={t("translate.configKeys")}
          >
            <Settings className="h-3.5 w-3.5" />
          </button>

          <button
            type="button"
            onClick={() => void closeCurrentWindow()}
            className="rounded p-1 text-zinc-500 hover:bg-zinc-200/70 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
            title={t("common.closeEsc")}
          >
            <X className="h-3.5 w-3.5" />
          </button>
        </div>
      </div>

      {/* Error Banner */}
      {errorMsg && (
        <div className="flex items-center justify-between gap-2 border-b border-red-200 bg-red-50 px-3 py-1.5 text-[11px] text-red-700 dark:border-red-500/20 dark:bg-red-500/10 dark:text-red-300">
          <span className="line-clamp-2">{errorMsg}</span>
          {(errorMsg.includes("火山引擎") || errorMsg.includes("Volcengine")) && (
            <button
              type="button"
              onClick={() => void openWindow("settings")}
              className="shrink-0 rounded bg-red-100 px-2 py-0.5 text-red-800 hover:bg-red-200 dark:bg-red-500/20 dark:text-red-200 dark:hover:bg-red-500/30"
            >
              {t("common.configure")}
            </button>
          )}
        </div>
      )}

      {/* Main Content */}
      {mode === "image" && imageResult ? (
        <div className="flex min-h-0 flex-1 flex-col">
          {/* Image View Toolbar */}
          <div className="flex items-center justify-between border-b border-zinc-200/80 bg-white/80 px-3 py-1.5 text-xs dark:border-zinc-800/80 dark:bg-zinc-950/50">
            <div className="flex items-center gap-1">
              <button
                type="button"
                onClick={() => setImageViewMode("overlay")}
                className={`inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[11px] transition ${
                  imageViewMode === "overlay"
                    ? "bg-blue-600 text-white"
                    : "text-zinc-500 hover:bg-zinc-100 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                }`}
              >
                <Layers className="h-3 w-3" />
                <span>{t("translate.viewOverlay")}</span>
              </button>
              <button
                type="button"
                onClick={() => setImageViewMode("original")}
                className={`inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[11px] transition ${
                  imageViewMode === "original"
                    ? "bg-blue-600 text-white"
                    : "text-zinc-500 hover:bg-zinc-100 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                }`}
              >
                <Eye className="h-3 w-3" />
                <span>{t("translate.viewOriginal")}</span>
              </button>
              <button
                type="button"
                onClick={() => setImageViewMode("bilingual")}
                className={`inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[11px] transition ${
                  imageViewMode === "bilingual"
                    ? "bg-blue-600 text-white"
                    : "text-zinc-500 hover:bg-zinc-100 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                }`}
              >
                <Columns2 className="h-3 w-3" />
                <span>{t("translate.viewBilingual")}</span>
              </button>
            </div>

            <div className="flex items-center gap-2 text-[11px] text-zinc-500 dark:text-zinc-400">
              {imageTranslating ? (
                <span className="inline-flex items-center gap-1.5 text-blue-600 dark:text-blue-400">
                  <Loader2 className="h-3 w-3 animate-spin" />
                  <span>{t("translate.recognizing")}</span>
                </span>
              ) : (
                <span>
                  {t("translate.blocksFound", { n: imageResult.blocks.length })}
                </span>
              )}
              <button
                type="button"
                disabled={imageTranslating || imageResult.blocks.length === 0}
                onClick={() =>
                  void copyToClipboard(
                    imageResult.blocks.map((b) => b.translated).join("\n"),
                    "all-image"
                  )
                }
                className="inline-flex items-center gap-1 rounded-md border border-zinc-200 bg-zinc-50 px-2 py-0.5 text-zinc-700 hover:bg-zinc-100 disabled:opacity-40 dark:border-transparent dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
              >
                {copiedKey === "all-image" ? (
                  <Check className="h-3 w-3 text-emerald-500 dark:text-emerald-400" />
                ) : (
                  <Copy className="h-3 w-3" />
                )}
                <span>
                  {copiedKey === "all-image"
                    ? t("common.copied")
                    : t("translate.copyAll")}
                </span>
              </button>
            </div>
          </div>

          {/* Image Stage or Bilingual List */}
          {imageViewMode === "bilingual" ? (
            <div className="flex-1 overflow-y-auto p-3">
              {imageTranslating ? (
                <div className="flex h-full items-center justify-center gap-2 text-xs text-zinc-500 dark:text-zinc-400">
                  <Loader2 className="h-4 w-4 animate-spin text-blue-500 dark:text-blue-400" />
                  <span>{t("translate.recognizingFull")}</span>
                </div>
              ) : imageResult.blocks.length === 0 ? (
                <div className="flex h-full items-center justify-center text-xs text-zinc-500">
                  {t("translate.noTextFound")}
                </div>
              ) : (
                <ul className="space-y-2">
                  {imageResult.blocks.map((block, idx) => (
                    <li
                      key={`${idx}-${block.original.slice(0, 12)}`}
                      onClick={() => void copyToClipboard(block.translated, `blk-${idx}`)}
                      className="cursor-pointer rounded-lg border border-zinc-200/90 bg-white p-2.5 text-xs shadow-xs transition hover:border-blue-500/50 dark:border-zinc-800 dark:bg-zinc-950/60 dark:shadow-none"
                    >
                      <div className="text-[11px] text-zinc-500 dark:text-zinc-400">
                        {block.original}
                      </div>
                      <div className="mt-1 flex items-center justify-between gap-2 text-zinc-900 dark:text-zinc-100">
                        <span>{block.translated}</span>
                        {copiedKey === `blk-${idx}` && (
                          <span className="shrink-0 text-[10px] text-emerald-600 dark:text-emerald-400">
                            {t("common.copied")}
                          </span>
                        )}
                      </div>
                    </li>
                  ))}
                </ul>
              )}
            </div>
          ) : (
            <div className="relative flex min-h-0 flex-1 items-center justify-center overflow-auto bg-zinc-200/60 p-3 dark:bg-zinc-950">
              <div
                ref={imgContainerRef}
                className="relative inline-block max-h-full max-w-full overflow-hidden rounded-lg border border-zinc-300/80 shadow-lg dark:border-zinc-800"
              >
                <img
                  src={imageResult.image_data_url}
                  alt="translated screenshot"
                  onLoad={() => {
                    if (imgContainerRef.current) {
                      setImgRenderSize({
                        w: imgContainerRef.current.clientWidth,
                        h: imgContainerRef.current.clientHeight,
                      });
                    }
                  }}
                  className="block max-h-[calc(100vh-140px)] max-w-full object-contain"
                />

                {imageTranslating && (
                  <div className="absolute inset-0 flex items-center justify-center bg-zinc-950/35 backdrop-blur-[1px]">
                    <div className="flex items-center gap-2 rounded-full border border-zinc-200 bg-white/95 px-4 py-2 text-xs font-medium text-zinc-900 shadow-xl dark:border-zinc-700/80 dark:bg-zinc-900/95 dark:text-zinc-100">
                      <Loader2 className="h-3.5 w-3.5 animate-spin text-blue-600 dark:text-blue-400" />
                      <span>{t("translate.recognizingFull")}</span>
                    </div>
                  </div>
                )}

                {!imageTranslating &&
                  imageViewMode === "original" &&
                  imageResult.blocks.length > 0 && (
                    <OcrTextOverlay
                      blocks={imageResult.blocks.map((b) => ({
                        text: b.original,
                        x: b.x,
                        y: b.y,
                        width: b.width,
                        height: b.height,
                        bg_color: b.bg_color,
                        text_color: b.text_color,
                      }))}
                      width={imgRenderSize.w}
                      height={imgRenderSize.h}
                    />
                  )}

                {!imageTranslating &&
                  imageViewMode === "overlay" &&
                  imageResult.blocks.map((block, idx) => {
                    const boxH = block.height * imgRenderSize.h;
                    const fontSize = Math.max(
                      10,
                      Math.min(Math.round(boxH * 0.72), 22)
                    );
                    return (
                      <div
                        key={`${idx}-${block.x.toFixed(3)}-${block.y.toFixed(3)}`}
                        onMouseEnter={() => setHoveredBlock(block)}
                        onMouseLeave={() => setHoveredBlock(null)}
                        onClick={() =>
                          void copyToClipboard(block.translated, `ov-${idx}`)
                        }
                        style={{
                          left: `${block.x * 100}%`,
                          top: `${block.y * 100}%`,
                          minWidth: `${block.width * 100}%`,
                          minHeight: `${block.height * 100}%`,
                          backgroundColor: block.bg_color,
                          color: block.text_color,
                          fontSize: `${fontSize}px`,
                          lineHeight: 1.2,
                        }}
                        title={t("translate.blockTooltip", { text: block.original })}
                        className="absolute flex cursor-pointer items-center rounded-[3px] px-1 py-0.5 font-medium shadow-sm ring-1 ring-black/15 transition hover:z-20 hover:ring-2 hover:ring-blue-400"
                      >
                        <span className="break-words">{block.translated}</span>
                      </div>
                    );
                  })}
              </div>
            </div>
          )}

          {/* Hover Peek Footer for Image Mode */}
          <div className="flex items-center justify-between gap-2 border-t border-zinc-200/80 bg-white/90 px-3 py-1.5 text-[11px] text-zinc-500 dark:border-zinc-800/80 dark:bg-zinc-950/70 dark:text-zinc-400">
            <span className="truncate">
              {imageTranslating
                ? t("translate.footerTranslating")
                : hoveredBlock
                  ? t("translate.footerOriginal", { text: hoveredBlock.original })
                  : imageResult.blocks.length === 0
                    ? t("translate.noTextHint")
                    : t("translate.footerHoverHint")}
            </span>
            <span className="shrink-0 font-mono text-[10px] text-zinc-400 dark:text-zinc-500">
              {imageResult.provider_id}
            </span>
          </div>
        </div>
      ) : (
        /* Text Mode */
        <div className="grid min-h-0 flex-1 grid-rows-2 gap-2.5 p-3">
          <div className="flex flex-col overflow-hidden rounded-xl border border-zinc-200/90 bg-white shadow-xs focus-within:border-blue-500/70 dark:border-zinc-800 dark:bg-zinc-950/70 dark:shadow-none">
            <textarea
              ref={textareaRef}
              value={sourceText}
              onChange={(e) => setSourceText(e.target.value)}
              onKeyDown={(e) => {
                if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                  e.preventDefault();
                  void runTranslate(sourceText);
                }
              }}
              placeholder={t("translate.textPlaceholder")}
              autoFocus
              className="min-h-0 flex-1 resize-none bg-transparent p-2.5 text-sm text-zinc-900 placeholder-zinc-400 outline-none select-text dark:text-zinc-100 dark:placeholder-zinc-500"
            />
            <div className="flex items-center justify-between border-t border-zinc-100 px-2.5 py-1.5 text-[11px] text-zinc-400 dark:border-zinc-800/80 dark:text-zinc-500">
              <span>{t("clipboard.chars", { n: sourceText.length })}</span>
              <div className="flex items-center gap-2">
                {sourceText && (
                  <button
                    type="button"
                    onClick={() => {
                      setSourceText("");
                      setTranslatedText("");
                      setDetectedLang(null);
                      setErrorMsg(null);
                      textareaRef.current?.focus();
                    }}
                    className="text-zinc-500 hover:text-zinc-800 dark:text-zinc-400 dark:hover:text-zinc-200"
                  >
                    {t("common.clear")}
                  </button>
                )}
                <button
                  type="button"
                  disabled={loading || !sourceText.trim()}
                  onClick={() => void runTranslate(sourceText)}
                  className="inline-flex items-center gap-1 rounded-md bg-blue-600 px-2.5 py-1 text-xs font-medium text-white transition hover:bg-blue-500 disabled:opacity-50"
                >
                  {loading ? (
                    <Loader2 className="h-3 w-3 animate-spin" />
                  ) : (
                    <ArrowRightLeft className="h-3 w-3" />
                  )}
                  <span>{t("common.translate")}</span>
                </button>
              </div>
            </div>
          </div>

          <div className="flex flex-col overflow-hidden rounded-xl border border-zinc-200/90 bg-white shadow-xs dark:border-zinc-800 dark:bg-zinc-950/40 dark:shadow-none">
            <div className="min-h-0 flex-1 overflow-y-auto p-2.5 text-sm whitespace-pre-wrap text-zinc-900 select-text dark:text-zinc-100">
              {loading ? (
                <div className="flex h-full items-center justify-center gap-2 text-xs text-zinc-500 dark:text-zinc-400">
                  <Loader2 className="h-4 w-4 animate-spin text-blue-500 dark:text-blue-400" />
                  <span>{t("translate.translating")}</span>
                </div>
              ) : translatedText ? (
                translatedText
              ) : (
                <span className="text-zinc-400 dark:text-zinc-500">
                  {t("translate.outputPlaceholder")}
                </span>
              )}
            </div>
            <div className="flex items-center justify-between border-t border-zinc-100 px-2.5 py-1.5 text-[11px] text-zinc-400 dark:border-zinc-800/80 dark:text-zinc-500">
              <span>
                {detectedLang
                  ? t("translate.detectedLang", { lang: detectedLang })
                  : t("translate.currentEngine", { engine: activePlugin })}
              </span>
              <button
                type="button"
                disabled={!translatedText}
                onClick={() => void copyToClipboard(translatedText, "text-out")}
                className="inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-zinc-600 hover:bg-zinc-100 disabled:opacity-40 dark:text-zinc-300 dark:hover:bg-zinc-800"
              >
                {copiedKey === "text-out" ? (
                  <Check className="h-3 w-3 text-emerald-500 dark:text-emerald-400" />
                ) : (
                  <Copy className="h-3 w-3" />
                )}
                <span>
                  {copiedKey === "text-out"
                    ? t("common.copied")
                    : t("translate.copyResult")}
                </span>
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
