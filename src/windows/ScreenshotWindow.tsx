import { useEffect } from "react";
import { Scissors, Pin, X } from "lucide-react";
import { hideCurrentWindow } from "../lib/tauri";

export function ScreenshotWindow() {
  useEffect(() => {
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
    <div className="flex h-full w-full flex-col items-center justify-center bg-zinc-950/85 text-zinc-100">
      <div className="flex max-w-md flex-col items-center gap-3 rounded-2xl border border-zinc-700/80 bg-zinc-900/95 p-6 text-center shadow-2xl">
        <div className="flex items-center gap-2 text-blue-400">
          <Scissors className="h-5 w-5" />
          <Pin className="h-5 w-5" />
        </div>
        <h2 className="text-base font-semibold">PinClip 截图与标注层</h2>
        <p className="text-xs leading-relaxed text-zinc-400">
          截图模块骨架已就绪。后续将接入跨平台屏幕捕获、Canvas 框选标注（矩形 / 箭头 / 画笔 / 文字 / 马赛克）及一键钉图（Pin）。
        </p>
        <button
          type="button"
          onClick={() => void hideCurrentWindow()}
          className="mt-1 inline-flex items-center gap-1.5 rounded-lg bg-zinc-800 px-3 py-1.5 text-xs text-zinc-200 hover:bg-zinc-700"
        >
          <X className="h-3.5 w-3.5" />
          按 Esc 或点击退出
        </button>
      </div>
    </div>
  );
}
