import { useEffect, useState } from "react";
import { Languages, X } from "lucide-react";
import {
  hideCurrentWindow,
  listTranslatorPlugins,
  type TranslatorPluginMeta,
} from "../lib/tauri";

export function TranslateWindow() {
  const [plugins, setPlugins] = useState<TranslatorPluginMeta[]>([]);
  const [activePlugin, setActivePlugin] = useState("google-free");
  const [sourceText, setSourceText] = useState("");

  useEffect(() => {
    void listTranslatorPlugins()
      .then((list) => {
        setPlugins(list);
        if (list.length > 0) setActivePlugin(list[0].id);
      })
      .catch(() => {
        setPlugins([
          {
            id: "google-free",
            name: "Google 翻译 (免费)",
            description: "开箱即用，无需 API Key",
            requires_api_key: false,
            enabled: true,
          },
          {
            id: "volcengine",
            name: "火山引擎机器翻译",
            description: "支持官方 HMAC-SHA256 鉴权",
            requires_api_key: true,
            enabled: false,
          },
        ]);
      });

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        void hideCurrentWindow();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  return (
    <div className="flex h-full w-full flex-col overflow-hidden rounded-xl border border-zinc-700/80 bg-zinc-900/95 text-zinc-100 shadow-2xl">
      <div
        data-tauri-drag-region
        className="flex items-center justify-between border-b border-zinc-800 px-3 py-2"
      >
        <div className="flex items-center gap-2 text-xs font-medium text-zinc-200">
          <Languages className="h-4 w-4 text-blue-400" />
          <span>PinClip 翻译</span>
        </div>
        <div className="flex items-center gap-2">
          <select
            value={activePlugin}
            onChange={(e) => setActivePlugin(e.target.value)}
            className="rounded-md border border-zinc-700 bg-zinc-800 px-2 py-1 text-xs text-zinc-200 outline-none"
          >
            {plugins.map((p) => (
              <option key={p.id} value={p.id}>
                {p.name}
              </option>
            ))}
          </select>
          <button
            type="button"
            onClick={() => void hideCurrentWindow()}
            className="rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-200"
            title="关闭 (Esc)"
          >
            <X className="h-3.5 w-3.5" />
          </button>
        </div>
      </div>

      <div className="grid flex-1 grid-rows-2 gap-2 p-3">
        <textarea
          value={sourceText}
          onChange={(e) => setSourceText(e.target.value)}
          placeholder="输入或粘贴待翻译文本…"
          autoFocus
          className="h-full w-full resize-none rounded-lg border border-zinc-800 bg-zinc-950/70 p-2.5 text-sm text-zinc-100 placeholder-zinc-500 outline-none focus:border-blue-500/70"
        />
        <div className="flex flex-col justify-between rounded-lg border border-zinc-800 bg-zinc-950/40 p-2.5 text-sm text-zinc-400">
          <span>译文区域（下一步接入 Google 免费引擎与火山引擎 TranslateText 插件）</span>
          <span className="text-[11px] text-zinc-500">当前引擎：{activePlugin}</span>
        </div>
      </div>
    </div>
  );
}
