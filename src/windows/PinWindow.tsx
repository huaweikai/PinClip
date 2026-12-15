import { useEffect } from "react";
import { closeCurrentWindow } from "../lib/tauri";

interface PinWindowProps {
  windowLabel: string;
}

export function PinWindow({ windowLabel }: PinWindowProps) {
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        void closeCurrentWindow();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  return (
    <div
      data-tauri-drag-region
      onDoubleClick={() => void closeCurrentWindow()}
      className="flex h-full w-full cursor-move items-center justify-center rounded-lg border-2 border-blue-500/80 bg-zinc-900/95 p-4 text-xs text-zinc-200 shadow-2xl"
    >
      <div className="pointer-events-none text-center">
        <p className="font-medium">置顶贴图窗口 ({windowLabel})</p>
        <p className="mt-1 text-[11px] text-zinc-400">拖拽移动 · 双击或 Esc 关闭</p>
      </div>
    </div>
  );
}
