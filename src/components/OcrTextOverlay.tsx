import { useMemo } from "react";
import type { OcrBlock } from "../lib/tauri";

interface OcrTextOverlayProps {
  blocks: OcrBlock[];
  width: number;
  height: number;
}

const OVERLAY_FONT_FAMILY =
  '-apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Segoe UI", sans-serif';

let sharedMeasureCtx: CanvasRenderingContext2D | null = null;

function measureTextWidth(text: string, fontSize: number): number {
  if (typeof document === "undefined") {
    return text.length * fontSize * 0.65;
  }
  if (!sharedMeasureCtx) {
    const canvas = document.createElement("canvas");
    sharedMeasureCtx = canvas.getContext("2d");
  }
  if (!sharedMeasureCtx) {
    return text.length * fontSize * 0.65;
  }
  sharedMeasureCtx.font = `${fontSize}px ${OVERLAY_FONT_FAMILY}`;
  return sharedMeasureCtx.measureText(text).width;
}

/**
 * Live-Text style transparent selectable overlay positioned directly on top of an image.
 * Uses Canvas measureText + CSS scaleX (the same technique as PDF.js text layers) so
 * every character from the first glyph to the last aligns 1:1 with the image bounding box
 * without clipping or falling short.
 */
export function OcrTextOverlay({ blocks, width, height }: OcrTextOverlayProps) {
  const layout = useMemo(() => {
    if (blocks.length === 0 || width <= 0 || height <= 0) {
      return [];
    }
    return blocks.map((block) => {
      const boxW = Math.max(8, block.width * width);
      const boxH = Math.max(10, block.height * height);
      const fontSize = Math.max(9, Math.min(48, boxH * 0.86));
      const measuredW = Math.max(1, measureTextWidth(block.text, fontSize));
      const scaleX = Math.max(0.35, Math.min(2.8, boxW / measuredW));
      return { block, fontSize, scaleX };
    });
  }, [blocks, width, height]);

  if (layout.length === 0) {
    return null;
  }

  return (
    <div
      className="absolute inset-0 z-20 cursor-text select-text"
      onMouseDown={(e) => e.stopPropagation()}
      onDoubleClick={(e) => e.stopPropagation()}
    >
      {layout.map(({ block, fontSize, scaleX }, idx) => (
        <div
          key={`${idx}-${block.x.toFixed(4)}-${block.y.toFixed(4)}`}
          style={{
            left: `${block.x * 100}%`,
            top: `${block.y * 100}%`,
            width: `${block.width * 100}%`,
            height: `${block.height * 100}%`,
          }}
          className="absolute flex items-center rounded-[3px] border border-blue-400/45 bg-blue-500/10 text-transparent transition-colors hover:border-blue-500/75 hover:bg-blue-500/18"
          title={block.text}
        >
          <span
            style={{
              fontFamily: OVERLAY_FONT_FAMILY,
              fontSize: `${fontSize}px`,
              lineHeight: 1,
              transform: `scaleX(${scaleX})`,
              transformOrigin: "left center",
            }}
            className="inline-block whitespace-pre text-transparent selection:bg-blue-500/45 selection:text-transparent"
          >
            {block.text}
          </span>
          {idx < layout.length - 1 && <span className="sr-only">{"\n"}</span>}
        </div>
      ))}
    </div>
  );
}
