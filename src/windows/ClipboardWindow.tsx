import { useCallback, useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import {
  Search,
  Image as ImageIcon,
  FileText,
  Pin,
  Trash2,
  X,
  Eraser,
  ShieldAlert,
  Languages,
} from "lucide-react";
import { useI18n } from "../i18n";
import type { TranslationKey } from "../i18n/locales/zh-CN";
import {
  checkAccessibilityPermission,
  clearUnpinnedClipboard,
  copyClipboardItem,
  deleteClipboardItem,
  hideClipboardWindow,
  listClipboardItems,
  openTranslateWithText,
  togglePinClipboardItem,
  type ClipFilter,
  type ClipItem,
} from "../lib/tauri";

const FILTER_TABS: { key: ClipFilter; labelKey: TranslationKey }[] = [
  { key: "all", labelKey: "clipboard.tabAll" },
  { key: "text", labelKey: "clipboard.tabText" },
  { key: "image", labelKey: "clipboard.tabImage" },
  { key: "pinned", labelKey: "clipboard.tabPinned" },
];

export function ClipboardWindow() {
  const { t } = useI18n();

  const [items, setItems] = useState<ClipItem[]>([]);
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<ClipFilter>("all");
  const [selectedIndex, setSelectedIndex] = useState<number>(-1);
  const [confirmClear, setConfirmClear] = useState(false);
  const [hasAccessibility, setHasAccessibility] = useState(true);

  const inputRef = useRef<HTMLInputElement>(null);
  const rowRefs = useRef<Map<number, HTMLLIElement>>(new Map());
  const queryRef = useRef(query);
  const filterRef = useRef(filter);
  const isPastingRef = useRef(false);
  const clearTimerRef = useRef<number | null>(null);
  queryRef.current = query;
  filterRef.current = filter;

  const formatRelativeTime = useCallback(
    (timestampMs: number): string => {
      const diffSec = Math.max(0, Math.floor((Date.now() - timestampMs) / 1000));
      if (diffSec < 15) return t("time.justNow");
      if (diffSec < 60) return t("time.secondsAgo", { n: diffSec });
      const diffMin = Math.floor(diffSec / 60);
      if (diffMin < 60) return t("time.minutesAgo", { n: diffMin });
      const diffHour = Math.floor(diffMin / 60);
      if (diffHour < 24) return t("time.hoursAgo", { n: diffHour });
      const diffDay = Math.floor(diffHour / 24);
      if (diffDay < 7) return t("time.daysAgo", { n: diffDay });
      const d = new Date(timestampMs);
      return `${d.getMonth() + 1}/${d.getDate()}`;
    },
    [t]
  );

  const fetchItems = useCallback(async (q: string, f: ClipFilter) => {
    try {
      const list = await listClipboardItems({
        query: q,
        filter: f,
        limit: 80,
      });
      setItems(list);
    } catch (err) {
      console.error("Failed to fetch clipboard items:", err);
    }
  }, []);

  useEffect(() => {
    void fetchItems(query, filter);
  }, [query, filter, fetchItems]);

  useEffect(() => {
    let disposed = false;
    let unlistenChanged: (() => void) | undefined;
    let unlistenOpened: (() => void) | undefined;

    const refreshAccessibility = () => {
      void checkAccessibilityPermission(false)
        .then(setHasAccessibility)
        .catch(() => {});
    };

    const resetToSearchMode = () => {
      isPastingRef.current = false;
      setQuery("");
      setFilter("all");
      setSelectedIndex(-1);
      setConfirmClear(false);
      if (clearTimerRef.current !== null) {
        window.clearTimeout(clearTimerRef.current);
        clearTimerRef.current = null;
      }
      refreshAccessibility();
      requestAnimationFrame(() => {
        inputRef.current?.focus();
      });
    };

    refreshAccessibility();

    void listen("clipboard:changed", () => {
      void fetchItems(queryRef.current, filterRef.current);
    }).then((fn) => {
      if (disposed) fn();
      else unlistenChanged = fn;
    });

    void listen("clipboard:opened", () => {
      resetToSearchMode();
      void fetchItems("", "all");
    }).then((fn) => {
      if (disposed) fn();
      else unlistenOpened = fn;
    });

    const onFocus = () => {
      inputRef.current?.focus();
    };
    window.addEventListener("focus", onFocus);
    inputRef.current?.focus();

    return () => {
      disposed = true;
      if (clearTimerRef.current !== null) {
        window.clearTimeout(clearTimerRef.current);
      }
      window.removeEventListener("focus", onFocus);
      unlistenChanged?.();
      unlistenOpened?.();
    };
  }, [fetchItems]);

  useEffect(() => {
    if (selectedIndex < 0) return;
    const item = items[selectedIndex];
    if (!item) return;
    rowRefs.current.get(item.id)?.scrollIntoView({ block: "nearest" });
  }, [selectedIndex, items]);

  useEffect(() => {
    if (selectedIndex >= items.length) {
      setSelectedIndex(items.length > 0 ? items.length - 1 : -1);
    }
  }, [items.length, selectedIndex]);

  const handleCopyAndHide = useCallback(async (id: number) => {
    if (isPastingRef.current) return;
    isPastingRef.current = true;
    try {
      const res = await copyClipboardItem(id, true);
      if (res.needs_permission) {
        setHasAccessibility(false);
      }
    } catch (err) {
      console.error("Failed to copy clipboard item:", err);
      await hideClipboardWindow();
    } finally {
      window.setTimeout(() => {
        isPastingRef.current = false;
      }, 250);
    }
  }, []);

  const handleTogglePin = useCallback(
    async (id: number) => {
      try {
        await togglePinClipboardItem(id);
        await fetchItems(query, filter);
      } catch (err) {
        console.error("Failed to toggle pin:", err);
      }
    },
    [fetchItems, query, filter]
  );

  const handleDelete = useCallback(
    async (id: number) => {
      try {
        await deleteClipboardItem(id);
        await fetchItems(query, filter);
      } catch (err) {
        console.error("Failed to delete item:", err);
      }
    },
    [fetchItems, query, filter]
  );

  const handleClearUnpinned = useCallback(async () => {
    if (!confirmClear) {
      setConfirmClear(true);
      if (clearTimerRef.current !== null) {
        window.clearTimeout(clearTimerRef.current);
      }
      clearTimerRef.current = window.setTimeout(() => {
        setConfirmClear(false);
        clearTimerRef.current = null;
      }, 3000);
      return;
    }
    if (clearTimerRef.current !== null) {
      window.clearTimeout(clearTimerRef.current);
      clearTimerRef.current = null;
    }
    setConfirmClear(false);
    try {
      await clearUnpinnedClipboard();
      await fetchItems(query, filter);
    } catch (err) {
      console.error("Failed to clear clipboard:", err);
    }
  }, [confirmClear, fetchItems, query, filter]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.isComposing || e.keyCode === 229) return;

      if (e.key === "Escape") {
        e.preventDefault();
        void hideClipboardWindow();
        return;
      }

      if (e.key === "ArrowDown") {
        e.preventDefault();
        if (items.length === 0) return;
        setSelectedIndex((prev) =>
          prev < 0 ? 0 : Math.min(prev + 1, items.length - 1)
        );
        return;
      }

      if (e.key === "ArrowUp") {
        e.preventDefault();
        setSelectedIndex((prev) => {
          if (prev <= 0) {
            inputRef.current?.focus();
            return -1;
          }
          return prev - 1;
        });
        return;
      }

      if (e.key === "Tab") {
        e.preventDefault();
        const idx = FILTER_TABS.findIndex((tab) => tab.key === filter);
        const next = FILTER_TABS[(idx + 1) % FILTER_TABS.length];
        setFilter(next.key);
        setSelectedIndex(-1);
        inputRef.current?.focus();
        return;
      }

      if (e.key === "Enter") {
        const target =
          selectedIndex >= 0
            ? items[selectedIndex]
            : query.trim().length > 0
              ? items[0]
              : undefined;
        if (target) {
          e.preventDefault();
          void handleCopyAndHide(target.id);
        }
        return;
      }

      if (
        (e.metaKey || e.ctrlKey) &&
        e.key === "Backspace" &&
        selectedIndex >= 0 &&
        items[selectedIndex]
      ) {
        e.preventDefault();
        void handleDelete(items[selectedIndex].id);
      }
    };

    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [items, selectedIndex, filter, query, handleCopyAndHide, handleDelete]);

  return (
    <div className="flex h-full w-full flex-col overflow-hidden rounded-xl border border-zinc-200/90 bg-white/95 text-zinc-900 shadow-2xl dark:border-zinc-700/80 dark:bg-zinc-900/95 dark:text-zinc-100">
      {/* Search Bar */}
      <div
        data-tauri-drag-region
        className="flex items-center gap-2 border-b border-zinc-200/80 bg-[#f4f6fa]/80 px-3 py-2.5 dark:border-zinc-800 dark:bg-transparent"
      >
        <Search className="h-4 w-4 shrink-0 text-zinc-400" />
        <input
          ref={inputRef}
          type="text"
          value={query}
          onChange={(e) => {
            setQuery(e.target.value);
            setSelectedIndex(-1);
          }}
          placeholder={t("clipboard.searchPlaceholder")}
          className="w-full bg-transparent text-sm text-zinc-900 placeholder-zinc-400 outline-none dark:text-zinc-100 dark:placeholder-zinc-500"
        />
        {query && (
          <button
            type="button"
            onClick={() => {
              setQuery("");
              setSelectedIndex(-1);
              inputRef.current?.focus();
            }}
            className="rounded p-1 text-zinc-400 hover:bg-zinc-200/70 hover:text-zinc-700 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
            title={t("clipboard.clearSearch")}
          >
            <X className="h-3.5 w-3.5" />
          </button>
        )}
      </div>

      {/* Filter Tabs + Clear Action */}
      <div className="flex items-center gap-1 border-b border-zinc-200/70 px-3 py-1.5 text-xs dark:border-zinc-800/80">
        {FILTER_TABS.map((tab) => (
          <button
            key={tab.key}
            type="button"
            onClick={() => {
              setFilter(tab.key);
              setSelectedIndex(-1);
              inputRef.current?.focus();
            }}
            className={`rounded-md px-2 py-0.5 transition ${
              filter === tab.key
                ? "bg-blue-600 text-white"
                : "text-zinc-500 hover:bg-zinc-100 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
            }`}
          >
            {t(tab.labelKey)}
          </button>
        ))}

        <button
          type="button"
          onClick={() => void handleClearUnpinned()}
          className={`ml-auto inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[11px] transition ${
            confirmClear
              ? "bg-red-600 text-white"
              : "text-zinc-400 hover:bg-zinc-100 hover:text-zinc-700 dark:text-zinc-500 dark:hover:bg-zinc-800 dark:hover:text-zinc-300"
          }`}
          title={t("clipboard.clearTitle")}
        >
          <Eraser className="h-3 w-3" />
          <span>
            {confirmClear ? t("clipboard.confirmClear") : t("clipboard.clearHistory")}
          </span>
        </button>
      </div>

      {/* macOS Accessibility Permission Hint */}
      {!hasAccessibility && (
        <div className="flex items-center justify-between gap-2 border-b border-amber-200 bg-amber-50 px-3 py-1.5 text-[11px] text-amber-800 dark:border-amber-500/20 dark:bg-amber-500/10 dark:text-amber-300">
          <div className="flex items-center gap-1.5">
            <ShieldAlert className="h-3.5 w-3.5 shrink-0" />
            <span>{t("clipboard.accessibilityBanner")}</span>
          </div>
          <button
            type="button"
            onClick={() => {
              void checkAccessibilityPermission(true).then(setHasAccessibility);
            }}
            className="shrink-0 rounded bg-amber-200/80 px-2 py-0.5 font-medium text-amber-900 hover:bg-amber-200 dark:bg-amber-500/20 dark:text-amber-200 dark:hover:bg-amber-500/30"
          >
            {t("clipboard.grantPermission")}
          </button>
        </div>
      )}

      {/* History List */}
      <div className="flex-1 overflow-y-auto p-2">
        {items.length === 0 ? (
          <div className="flex h-full flex-col items-center justify-center gap-1.5 text-xs text-zinc-400 dark:text-zinc-500">
            <p>{query ? t("clipboard.emptySearch") : t("clipboard.emptyList")}</p>
            {!query && (
              <p className="text-[11px] text-zinc-400 dark:text-zinc-600">
                {t("clipboard.emptyHint")}
              </p>
            )}
          </div>
        ) : (
          <ul className="space-y-1">
            {items.map((item, idx) => {
              const active = idx === selectedIndex;
              return (
                <li
                  key={item.id}
                  ref={(el) => {
                    if (el) rowRefs.current.set(item.id, el);
                    else rowRefs.current.delete(item.id);
                  }}
                  onMouseEnter={() => setSelectedIndex(idx)}
                  onClick={() => void handleCopyAndHide(item.id)}
                  className={`group flex cursor-pointer items-start gap-2.5 rounded-lg px-2.5 py-2 text-xs transition ${
                    active
                      ? "bg-blue-50 ring-1 ring-blue-400/70 dark:bg-blue-600/25 dark:ring-blue-500/60"
                      : "hover:bg-zinc-100/90 dark:hover:bg-zinc-800/80"
                  }`}
                >
                  {item.kind === "image" ? (
                    <div className="relative h-12 w-16 shrink-0 overflow-hidden rounded-md border border-zinc-200 bg-zinc-100 dark:border-zinc-700/80 dark:bg-zinc-950">
                      {item.thumbnail_data_url ? (
                        <img
                          src={item.thumbnail_data_url}
                          alt={item.content}
                          className="h-full w-full object-cover"
                        />
                      ) : (
                        <div className="flex h-full w-full items-center justify-center text-emerald-500 dark:text-emerald-400">
                          <ImageIcon className="h-4 w-4" />
                        </div>
                      )}
                    </div>
                  ) : (
                    <FileText className="mt-0.5 h-4 w-4 shrink-0 text-sky-500 dark:text-sky-400" />
                  )}

                  <div className="min-w-0 flex-1">
                    {item.kind === "image" ? (
                      <div className="flex items-center gap-1.5 font-medium text-zinc-900 dark:text-zinc-100">
                        <span>{t("common.image")}</span>
                        {item.image_width && item.image_height && (
                          <span className="rounded bg-zinc-100 px-1.5 py-0.5 font-mono text-[10px] text-zinc-500 dark:bg-zinc-800 dark:text-zinc-400">
                            {item.image_width} × {item.image_height}
                          </span>
                        )}
                      </div>
                    ) : (
                      <p className="line-clamp-2 break-all whitespace-pre-wrap text-zinc-800 dark:text-zinc-100">
                        {item.content}
                      </p>
                    )}

                    <div className="mt-1 flex items-center gap-2 text-[10px] text-zinc-400 dark:text-zinc-500">
                      <span>{formatRelativeTime(item.updated_at)}</span>
                      {item.kind === "text" && (
                        <span>{t("clipboard.chars", { n: item.content.length })}</span>
                      )}
                      {item.pinned && (
                        <span className="inline-flex items-center gap-0.5 text-amber-600 dark:text-amber-400">
                          <Pin className="h-2.5 w-2.5" />
                          {t("clipboard.pinned")}
                        </span>
                      )}
                    </div>
                  </div>

                  {/* Row Actions */}
                  <div
                    className={`flex shrink-0 items-center gap-0.5 transition ${
                      active || item.pinned
                        ? "opacity-100"
                        : "opacity-0 group-hover:opacity-100"
                    }`}
                  >
                    {item.kind === "text" && (
                      <button
                        type="button"
                        onClick={(e) => {
                          e.stopPropagation();
                          void hideClipboardWindow().then(() =>
                            openTranslateWithText(item.content)
                          );
                        }}
                        className="rounded p-1 text-zinc-400 transition hover:bg-zinc-200/80 hover:text-blue-600 dark:text-zinc-500 dark:hover:bg-zinc-800 dark:hover:text-blue-400"
                        title={t("clipboard.translateItem")}
                      >
                        <Languages className="h-3.5 w-3.5" />
                      </button>
                    )}
                    <button
                      type="button"
                      onClick={(e) => {
                        e.stopPropagation();
                        void handleTogglePin(item.id);
                      }}
                      className={`rounded p-1 transition ${
                        item.pinned
                          ? "text-amber-500 hover:bg-zinc-200/80 dark:text-amber-400 dark:hover:bg-zinc-800"
                          : "text-zinc-400 hover:bg-zinc-200/80 hover:text-zinc-700 dark:text-zinc-500 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                      }`}
                      title={item.pinned ? t("clipboard.unpin") : t("clipboard.pin")}
                    >
                      <Pin className="h-3.5 w-3.5" />
                    </button>
                    <button
                      type="button"
                      onClick={(e) => {
                        e.stopPropagation();
                        void handleDelete(item.id);
                      }}
                      className="rounded p-1 text-zinc-400 transition hover:bg-zinc-200/80 hover:text-red-600 dark:text-zinc-500 dark:hover:bg-zinc-800 dark:hover:text-red-400"
                      title={t("clipboard.deleteHint")}
                    >
                      <Trash2 className="h-3.5 w-3.5" />
                    </button>
                  </div>
                </li>
              );
            })}
          </ul>
        )}
      </div>

      {/* Footer Keyboard Hints */}
      <div className="flex items-center justify-between border-t border-zinc-200/80 bg-[#f4f6fa]/80 px-3 py-1.5 text-[10px] text-zinc-500 dark:border-zinc-800/80 dark:bg-zinc-950/50">
        <span>{t("clipboard.footerHints")}</span>
        <span>{t("clipboard.footerCount", { n: items.length })}</span>
      </div>
    </div>
  );
}
