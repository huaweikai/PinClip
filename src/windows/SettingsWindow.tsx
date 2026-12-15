import { useEffect, useState } from "react";
import { ClipboardList, Languages, Scissors, Settings } from "lucide-react";
import {
  getShortcuts,
  listTranslatorPlugins,
  openWindow,
  type ShortcutConfig,
  type TranslatorPluginMeta,
} from "../lib/tauri";

export function SettingsWindow() {
  const [shortcuts, setShortcuts] = useState<ShortcutConfig>({
    clipboard: "Alt+V",
    screenshot: "Alt+A",
    translate: "Alt+T",
  });
  const [plugins, setPlugins] = useState<TranslatorPluginMeta[]>([]);

  useEffect(() => {
    void getShortcuts().then(setShortcuts).catch(() => {});
    void listTranslatorPlugins().then(setPlugins).catch(() => {});
  }, []);

  return (
    <div className="flex h-full w-full flex-col bg-zinc-950 text-zinc-100">
      <header className="flex items-center justify-between border-b border-zinc-800 px-5 py-4">
        <div className="flex items-center gap-2.5">
          <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-blue-600/20 text-blue-400">
            <Settings className="h-4 w-4" />
          </div>
          <div>
            <h1 className="text-sm font-semibold">PinClip</h1>
            <p className="text-xs text-zinc-400">
              轻量跨平台 截图 · 翻译 · 剪贴板 一体工具
            </p>
          </div>
        </div>
        <span className="rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2.5 py-0.5 text-[11px] text-emerald-400">
          菜单栏常驻中
        </span>
      </header>

      <main className="flex-1 space-y-5 overflow-y-auto p-5">
        <section className="space-y-2.5">
          <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
            快捷入口 & 全局快捷键
          </h2>
          <div className="grid grid-cols-3 gap-3">
            <button
              type="button"
              onClick={() => void openWindow("clipboard")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3.5 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <ClipboardList className="h-4 w-4 text-sky-400" />
              <div>
                <div className="text-xs font-medium">剪贴板历史</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.clipboard}
                </div>
              </div>
            </button>

            <button
              type="button"
              onClick={() => void openWindow("screenshot")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3.5 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <Scissors className="h-4 w-4 text-amber-400" />
              <div>
                <div className="text-xs font-medium">截图 & 贴图</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.screenshot}
                </div>
              </div>
            </button>

            <button
              type="button"
              onClick={() => void openWindow("translate")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3.5 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <Languages className="h-4 w-4 text-emerald-400" />
              <div>
                <div className="text-xs font-medium">快捷翻译</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.translate}
                </div>
              </div>
            </button>
          </div>
        </section>

        <section className="space-y-2.5">
          <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
            已注册翻译插件
          </h2>
          <div className="divide-y divide-zinc-800 rounded-xl border border-zinc-800 bg-zinc-900/50">
            {plugins.map((plugin) => (
              <div
                key={plugin.id}
                className="flex items-center justify-between px-4 py-3 text-xs"
              >
                <div>
                  <div className="font-medium text-zinc-200">{plugin.name}</div>
                  <div className="mt-0.5 text-[11px] text-zinc-400">
                    {plugin.description}
                  </div>
                </div>
                <span
                  className={`rounded-md px-2 py-0.5 text-[11px] ${
                    plugin.enabled
                      ? "bg-blue-500/15 text-blue-400"
                      : "bg-zinc-800 text-zinc-400"
                  }`}
                >
                  {plugin.enabled ? "已启用" : "待配置 Key"}
                </span>
              </div>
            ))}
          </div>
        </section>
      </main>
    </div>
  );
}
