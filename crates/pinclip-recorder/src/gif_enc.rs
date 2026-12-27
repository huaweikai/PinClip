use std::fs::File;
use std::io::BufWriter;
use std::path::Path;

use gif::{Encoder, Frame, Repeat};

const MAX_GIF_EDGE: u32 = 1080;

pub struct StreamingGifEncoder {
    encoder: Encoder<BufWriter<File>>,
    out_w: u16,
    out_h: u16,
    src_w: u32,
    src_h: u32,
    scratch: Vec<u8>,
}

impl StreamingGifEncoder {
    pub fn create(path: &Path, src_w: u32, src_h: u32, max_edge: Option<u32>) -> Result<Self, String> {
        let (out_w, out_h) = compute_gif_dimensions(src_w, src_h, max_edge);
        let file = File::create(path).map_err(|e| format!("创建 GIF 文件失败: {e}"))?;
        let writer = BufWriter::with_capacity(64 * 1024, file);
        let mut encoder =
            Encoder::new(writer, out_w, out_h, &[]).map_err(|e| format!("初始化 GIF 编码器失败: {e}"))?;
        encoder
            .set_repeat(Repeat::Infinite)
            .map_err(|e| format!("设置 GIF 循环失败: {e}"))?;
        Ok(Self {
            encoder,
            out_w,
            out_h,
            src_w,
            src_h,
            scratch: vec![0u8; usize::from(out_w) * usize::from(out_h) * 4],
        })
    }

    pub fn dimensions(&self) -> (u32, u32) {
        (u32::from(self.out_w), u32::from(self.out_h))
    }

    /// Writes a top-down BGRA frame (as captured by Windows GDI or macOS ScreenCaptureKit).
    pub fn write_bgra_frame(&mut self, bgra: &[u8], delay_cs: u16) -> Result<(), String> {
        let ow = usize::from(self.out_w);
        let oh = usize::from(self.out_h);
        let sw = self.src_w as usize;
        let sh = self.src_h as usize;
        if bgra.len() < sw * sh * 4 {
            return Err("GIF 帧缓冲区尺寸不足".to_string());
        }

        if ow == sw && oh == sh {
            let total_pixels = ow * oh;
            for p in 0..total_pixels {
                let i = p * 4;
                self.scratch[i] = bgra[i + 2];
                self.scratch[i + 1] = bgra[i + 1];
                self.scratch[i + 2] = bgra[i];
                self.scratch[i + 3] = 255;
            }
        } else {
            // Fast nearest-box sampling keeping UI edges crisp while capping 4K captures cleanly.
            for dy in 0..oh {
                let sy = (dy * sh) / oh;
                let src_row = sy * sw;
                let dst_row = dy * ow;
                for dx in 0..ow {
                    let sx = (dx * sw) / ow;
                    let si = (src_row + sx) * 4;
                    let di = (dst_row + dx) * 4;
                    self.scratch[di] = bgra[si + 2];
                    self.scratch[di + 1] = bgra[si + 1];
                    self.scratch[di + 2] = bgra[si];
                    self.scratch[di + 3] = 255;
                }
            }
        }

        let mut frame = Frame::from_rgba_speed(self.out_w, self.out_h, &mut self.scratch, 10);
        frame.delay = delay_cs.max(2);
        self.encoder
            .write_frame(&frame)
            .map_err(|e| format!("写入 GIF 帧失败: {e}"))?;
        Ok(())
    }
}

fn compute_gif_dimensions(src_w: u32, src_h: u32, max_edge: Option<u32>) -> (u16, u16) {
    let cap = max_edge
        .filter(|v| *v >= 16)
        .map(|v| v.min(1280))
        .unwrap_or(MAX_GIF_EDGE);
    let long_edge = src_w.max(src_h).max(1);
    let (w, h) = if long_edge > cap {
        let scale = cap as f64 / long_edge as f64;
        (
            ((src_w as f64 * scale).round() as u32).max(16),
            ((src_h as f64 * scale).round() as u32).max(16),
        )
    } else {
        (src_w.max(16), src_h.max(16))
    };
    (w.min(u16::MAX as u32) as u16, h.min(u16::MAX as u32) as u16)
}
