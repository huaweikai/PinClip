import { useEffect, useMemo, useRef, useState } from "react";
import { Search, Image as ImageIcon, FileText, X } from "lucide-react";
import { hideCurrentWindow } from "../lib/tauri";

type FilterKind = "all" | "text" | "image";

interface PreviewClipItem {
  id: string;
  kind: "text" | "image";
  preview: string;
  createdAt: string;
}

const SAMPLE_ITEMS: PreviewClipItem[] = [
  {
    id: "demo-1",
    kind: "text",
    preview: "PinClip 剪贴板骨架已就绪 — 下一步接入 Rust 系统剪贴板监听与 SQLite 持久化",
    createdAt: "刚刚",
  },
  {
    id: "demo-2",
    kind: "text",
    preview: "按 ↓ 立即选中最新记录，↑ / ↓ 切换，Enter 复制，Esc 隐藏窗口",
    createdAt: "1 分钟前",
  },
  {
    id: "demo-3",
    kind: "image",
    preview: "截图图片将只落盘存路径与缩略图，保持低内存占用",
    createdAt: "5 分钟前",
  },
];

export function ClipboardWindow() {
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<FilterKind>("all");
  // -1 means cursor is in search input; pressing ArrowDown selects index 0 (newest item)
  const [selectedIndex, setSelectedIndex] = useState<number>(-1);
  const inputRef = useRef<HTMLInputElement>(null);

  const filteredItems = useMemo(() => {
    const q = query.trim().toLowerCase();
    return SAMPLE_ITEMS.filter((item) => {
      if (filter !== "all" && item.kind !== filter) return false;
      if (!q) return true;
      return item.preview.toLowerCase().includes(q);
    });
  }, [query, filter]);

  useEffect(() => {
    const focusSearch = () => {
      setSelectedIndex(-1);
      inputRef.current?.focus();
    };
    focusSearch();
    window.addEventListener("focus", focusSearch);
    return () => window.removeEventListener("focus", focusSearch);
  }, []);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        void hideCurrentWindow();
        return;
      }
      if (e.key === "ArrowDown") {
        e.preventDefault();
        if (filteredItems.length === 0) return;
        setSelectedIndex((prev) =>
          prev < 0 ? 0 : Math.min(prev + 1, filteredItems.length - 1)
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
      if (e.key === "Enter" && selectedIndex >= 0 && filteredItems[selectedIndex]) {
        e.preventDefault();
        void hideCurrentWindow();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [filteredItems, selectedIndex]);

  return (
    <div className="flex h-full w-full flex-col overflow-hidden rounded-xl border border-zinc-700/80 bg-zinc-900/95 text-zinc-100 shadow-2xl">
      <div
        data-tauri-drag-region
        className="flex items-center gap-2 border-b border-zinc-800 px-3 py-2.5"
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
          placeholder="搜索剪贴板历史…（按 ↓ 选中最新一条）"
          className="w-full bg-transparent text-sm text-zinc-100 placeholder-zinc-500 outline-none"
        />
        <button
          type="button"
          onClick={() => void hideCurrentWindow()}
          className="rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-200"
          title="关闭 (Esc)"
        >
          <X className="h-3.5 w-3.5" />
        </button>
      </div>

      <div className="flex items-center gap-1.5 border-b border-zinc-800/80 px-3 py-1.5 text-xs">
        {(["all", "text", "image"] as FilterKind[]).map((tab) => (
          <button
            key={tab}
            type="button"
            onClick={() => {
              setFilter(tab);
              setSelectedIndex(-1);
            }}
            className={`rounded-md px-2 py-0.5 transition ${
              filter === tab
                ? "bg-blue-600/90 text-white"
                : "text-zinc-400 hover:bg-zinc-800 hover:text-zinc-200"
            }`}
          >
            {tab === "all" ? "全部" : tab === "text" ? "文本" : "图片"}
          </button>
        ))}
        <span className="ml-auto text-[11px] text-zinc-500">
          ↑↓ 选择 · Enter 粘贴 · Esc 隐藏
        </span>
      </div>

      <div className="flex-1 overflow-y-auto p-2">
        {filteredItems.length === 0 ? (
          <div className="flex h-full items-center justify-center text-xs text-zinc-500">
            没有匹配的剪贴板记录
          </div>
        ) : (
          <ul className="space-y-1">
            {filteredItems.map((item, idx) => {
              const active = idx === selectedIndex;
              return (
                <li
                  key={item.id}
                  onMouseEnter={() => setSelectedIndex(idx)}
                  onClick={() => void hideCurrentWindow()}
                  className={`flex cursor-pointer items-start gap-2.5 rounded-lg px-2.5 py-2 text-xs transition ${
                    active
                      ? "bg-blue-600/25 ring-1 ring-blue-500/60"
                      : "hover:bg-zinc-800/80"
                  }`}
                >
                  {item.kind === "image" ? (
                    <ImageIcon className="mt-0.5 h-4 w-4 shrink-0 text-emerald-400" />
                  ) : (
                    <FileText className="mt-0.5 h-4 w-4 shrink-0 text-sky-400" />
                  )}
                  <div className="min-w-0 flex-1">
                    <p className="line-clamp-2 text-zinc-100">{item.preview}</p>
                    <p className="mt-1 text-[10px] text-zinc-500">{item.createdAt}</p>
                  </div>
                </li>
              );
            })}
          </ul>
        )}
      </div>
    </div>
  );
}
