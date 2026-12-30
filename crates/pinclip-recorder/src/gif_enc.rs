use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::Path;

use gif::{Encoder, Frame, Repeat};

const MAX_GIF_EDGE: u32 = 1080;
const MIN_FRAME_DELAY_CS: u64 = 2;

pub struct StreamingGifEncoder {
    encoder: Encoder<BufWriter<File>>,
    out_w: u16,
    out_h: u16,
    src_w: u32,
    src_h: u32,
    scratch: Vec<u8>,
    pending: Vec<u8>,
    first_frame_ms: Option<u64>,
    last_sample_ms: u64,
    written_cs: u64,
    frames: u64,
}

impl StreamingGifEncoder {
    pub fn create(
        path: &Path,
        src_w: u32,
        src_h: u32,
        max_edge: Option<u32>,
    ) -> Result<Self, String> {
        let (out_w, out_h) = compute_gif_dimensions(src_w, src_h, max_edge);
        let file = File::create(path).map_err(|e| format!("创建 GIF 文件失败: {e}"))?;
        let writer = BufWriter::with_capacity(64 * 1024, file);
        let mut encoder = Encoder::new(writer, out_w, out_h, &[])
            .map_err(|e| format!("初始化 GIF 编码器失败: {e}"))?;
        encoder
            .set_repeat(Repeat::Infinite)
            .map_err(|e| format!("设置 GIF 循环失败: {e}"))?;
        let output_bytes = usize::from(out_w) * usize::from(out_h) * 4;
        Ok(Self {
            encoder,
            out_w,
            out_h,
            src_w,
            src_h,
            scratch: vec![0; output_bytes],
            pending: vec![0; output_bytes],
            first_frame_ms: None,
            last_sample_ms: 0,
            written_cs: 0,
            frames: 0,
        })
    }

    #[cfg(target_os = "windows")]
    pub fn dimensions(&self) -> (u32, u32) {
        (u32::from(self.out_w), u32::from(self.out_h))
    }

    /// Holds one frame until the next change so the delay belongs to the image that was on screen.
    pub fn push_bgra_frame(&mut self, bgra: &[u8], timestamp_ms: u64) -> Result<(), String> {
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

        self.last_sample_ms = self.last_sample_ms.max(timestamp_ms);
        if let Some(first_ms) = self.first_frame_ms {
            let end_cs = timeline_cs(first_ms, self.last_sample_ms);
            if self.scratch == self.pending
                || end_cs.saturating_sub(self.written_cs) < MIN_FRAME_DELAY_CS
            {
                return Ok(());
            }
            self.write_pending(end_cs - self.written_cs)?;
        } else {
            self.first_frame_ms = Some(self.last_sample_ms);
        }
        std::mem::swap(&mut self.pending, &mut self.scratch);
        Ok(())
    }

    fn write_pending(&mut self, mut delay_cs: u64) -> Result<(), String> {
        let mut frame = Frame::from_rgba_speed(self.out_w, self.out_h, &mut self.pending, 10);
        while delay_cs > 0 {
            // Split very long dwells at the GIF field limit without producing a 1 cs remainder.
            let largest = u64::from(u16::MAX);
            let chunk = if delay_cs == largest + 1 {
                largest - 1
            } else {
                delay_cs.min(largest)
            };
            frame.delay = chunk as u16;
            self.encoder
                .write_frame(&frame)
                .map_err(|e| format!("写入 GIF 帧失败: {e}"))?;
            self.frames += 1;
            self.written_cs += chunk;
            delay_cs -= chunk;
        }
        Ok(())
    }

    pub fn finish(mut self, end_ms: u64) -> Result<(u64, u64), String> {
        let first_ms = self.first_frame_ms.ok_or("未捕获到任何画面帧")?;
        let end_cs = timeline_cs(first_ms, end_ms.max(self.last_sample_ms));
        self.write_pending(
            end_cs
                .saturating_sub(self.written_cs)
                .max(MIN_FRAME_DELAY_CS),
        )?;
        self.encoder
            .into_inner()
            .and_then(|mut writer| writer.flush())
            .map_err(|e| format!("封装 GIF 文件失败: {e}"))?;
        Ok((self.frames, self.written_cs * 10))
    }
}

fn timeline_cs(first_ms: u64, timestamp_ms: u64) -> u64 {
    // Round on the absolute timeline instead of rounding each frame independently.
    timestamp_ms.saturating_sub(first_ms).saturating_add(5) / 10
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

#[cfg(test)]
mod tests {
    use super::StreamingGifEncoder;
    use std::fs::{self, File};
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn output_path(name: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("pinclip-{name}-{}-{stamp}.gif", std::process::id()))
    }

    #[test]
    fn holds_each_distinct_frame_until_the_next_change_or_stop() {
        let path = output_path("gif-timing");
        let red = [0, 0, 255, 255].repeat(16 * 16);
        let blue = [255, 0, 0, 255].repeat(16 * 16);
        let mut encoder = StreamingGifEncoder::create(&path, 16, 16, None).unwrap();
        encoder.push_bgra_frame(&red, 100).unwrap();
        encoder.push_bgra_frame(&red, 165).unwrap();
        encoder.push_bgra_frame(&blue, 231).unwrap();
        encoder.push_bgra_frame(&blue, 400).unwrap();
        assert_eq!(encoder.finish(561).unwrap(), (2, 460));

        let mut options = gif::DecodeOptions::new();
        options.set_color_output(gif::ColorOutput::RGBA);
        let mut decoder = options.read_info(File::open(&path).unwrap()).unwrap();
        let first = decoder.read_next_frame().unwrap().unwrap();
        assert_eq!(first.delay, 13);
        assert_eq!(&first.buffer[..4], &[255, 0, 0, 255]);
        let last = decoder.read_next_frame().unwrap().unwrap();
        assert_eq!(last.delay, 33);
        assert_eq!(&last.buffer[..4], &[0, 0, 255, 255]);
        assert!(decoder.read_next_frame().unwrap().is_none());
        drop(decoder);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn rejects_a_recording_with_no_frames() {
        let path = output_path("gif-empty");
        let encoder = StreamingGifEncoder::create(&path, 16, 16, None).unwrap();
        assert!(encoder.finish(500).is_err());
        fs::remove_file(path).unwrap();
    }
}
