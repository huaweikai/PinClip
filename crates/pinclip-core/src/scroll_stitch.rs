use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use image::codecs::png::{CompressionType, FilterType as PngFilter, PngEncoder};
use image::{ColorType, ImageEncoder};
use serde::{Deserialize, Serialize};

pub const DEFAULT_MAX_STITCH_HEIGHT: u32 = 20_000;
pub const MAX_TOTAL_STITCH_PIXELS: u64 = 52_000_000; // ~13.5k rows at 4K width, keeps RAM bounded
pub const MIN_CAPTURE_DIM: u32 = 48;

const FULL_SAMPLE_COLS: usize = 128;
const COARSE_SAMPLE_COLS: usize = 16;
const PREVIEW_MAX_WIDTH: u32 = 160;
const PREVIEW_MAX_HEIGHT: u32 = 720;
const STATIC_ROW_MAD_THRESHOLD: f32 = 2.4;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScrollStartResult {
    pub session_id: u64,
    pub max_height: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScrollTickResult {
    /// "initialized" | "stitched" | "unchanged" | "too_fast" | "limit_reached"
    pub status: String,
    pub session_id: u64,
    pub width: u32,
    pub height: u32,
    pub added_rows: u32,
    pub frames: u32,
    /// Compact PNG preview (base64) emitted only when stitched height increases and `include_preview` is true.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview_png_b64: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScrollFinishResult {
    pub png_path: String,
    pub width: u32,
    pub height: u32,
    pub frames: u32,
}

/// Compact per-frame luminance signature extracted directly from BGRA (no full-frame RGB copy).
struct FrameFeatures {
    height: usize,
    full_cols: usize,
    coarse_cols: usize,
    /// Number of leading columns anchored inside the left gutter (`0..8px`).
    left_gutter_cols: usize,
    /// Flattened [height * full_cols] luminance values spanning left edge through right-of-content.
    full_luma: Vec<u8>,
    /// Flattened [height * coarse_cols] compact signature for fast 1px-resolution exhaustive scan.
    coarse_luma: Vec<u8>,
}

impl FrameFeatures {
    fn from_bgra(bgra: &[u8], width: usize, height: usize, stride: usize) -> Self {
        let (x0, x1) = active_x_range(width);
        let span = (x1 - x0).max(1);

        // Always include the left edge columns (R-01) plus evenly distributed columns across the active region.
        let full_xs = build_sample_columns(x0, x1, width, FULL_SAMPLE_COLS);
        let full_cols = full_xs.len();
        let left_gutter_cols = full_xs.iter().take_while(|&&x| x < 8).count().max(1);
        let coarse_xs = build_sample_columns(x0, x1, width, COARSE_SAMPLE_COLS.min(span));
        let coarse_cols = coarse_xs.len();

        let mut full_luma = vec![0u8; height * full_cols];
        let mut coarse_luma = vec![0u8; height * coarse_cols];

        for y in 0..height {
            let src_row = &bgra[y * stride..y * stride + width * 4];
            let dst_full = &mut full_luma[y * full_cols..(y + 1) * full_cols];
            for (c, &x) in full_xs.iter().enumerate() {
                let off = x * 4;
                let b = u32::from(src_row[off]);
                let g = u32::from(src_row[off + 1]);
                let r = u32::from(src_row[off + 2]);
                dst_full[c] = ((r * 77 + g * 150 + b * 29) >> 8) as u8;
            }

            let dst_coarse = &mut coarse_luma[y * coarse_cols..(y + 1) * coarse_cols];
            for (c, &x) in coarse_xs.iter().enumerate() {
                let off = x * 4;
                let b = u32::from(src_row[off]);
                let g = u32::from(src_row[off + 1]);
                let r = u32::from(src_row[off + 2]);
                dst_coarse[c] = ((r * 77 + g * 150 + b * 29) >> 8) as u8;
            }
        }

        Self {
            height,
            full_cols,
            coarse_cols,
            left_gutter_cols,
            full_luma,
            coarse_luma,
        }
    }

    #[inline]
    fn full_row(&self, y: usize) -> &[u8] {
        let off = y * self.full_cols;
        &self.full_luma[off..off + self.full_cols]
    }

    #[inline]
    fn coarse_row(&self, y: usize) -> &[u8] {
        let off = y * self.coarse_cols;
        &self.coarse_luma[off..off + self.coarse_cols]
    }
}

/// Preserves the left edge (where group markers/gutters live, e.g. R-01) while excluding
/// the right-hand OS scrollbar (~22px) on wider captures during matching.
fn active_x_range(width: usize) -> (usize, usize) {
    if width >= 160 {
        let right = width.saturating_sub(22);
        if right >= 120 {
            return (0, right);
        }
    }
    (0, width)
}

fn build_sample_columns(x0: usize, x1: usize, width: usize, target_cols: usize) -> Vec<usize> {
    let span = (x1 - x0).max(1);
    let count = target_cols.min(span).max(1);
    let mut xs = Vec::with_capacity(count + 4);
    // Explicitly anchor left gutter columns so narrow left-side cues are never missed.
    for lx in [0usize, 2, 4, 6] {
        if lx >= x0 && lx < x1 && xs.len() < count {
            xs.push(lx);
        }
    }
    let remaining = count.saturating_sub(xs.len());
    if remaining > 0 {
        for c in 0..remaining {
            let x = x0 + ((c + 1) * span) / (remaining + 1);
            let clamped = x.min(width - 1);
            if !xs.contains(&clamped) {
                xs.push(clamped);
            }
        }
    }
    xs.sort_unstable();
    xs
}

#[inline]
fn row_mad(a: &[u8], b: &[u8]) -> f32 {
    let mut sum: u32 = 0;
    for (&x, &y) in a.iter().zip(b.iter()) {
        sum += x.abs_diff(y) as u32;
    }
    sum as f32 / (a.len().max(1) as f32)
}

fn convert_bgra_rows_to_rgb(
    bgra: &[u8],
    width: usize,
    stride: usize,
    start_row: usize,
    end_row: usize,
    out: &mut Vec<u8>,
) {
    let rows = end_row.saturating_sub(start_row);
    out.reserve(rows * width * 3);
    for y in start_row..end_row {
        let src = &bgra[y * stride..y * stride + width * 4];
        for x in 0..width {
            let si = x * 4;
            out.push(src[si + 2]);
            out.push(src[si + 1]);
            out.push(src[si]);
        }
    }
}

pub struct ScrollStitchSession {
    session_id: u64,
    requested_max_height: u32,
    effective_max_height: u32,
    width: usize,
    frame_height: usize,
    /// Stitched RGB24 rows from top of Frame 0 through bottom of moving content band.
    body_rgb: Vec<u8>,
    /// Latest static sticky footer RGB24 rows (appended once on export).
    footer_rgb: Vec<u8>,
    active_footer: usize,
    prev_feat: Option<FrameFeatures>,
    frames: u32,
}

impl ScrollStitchSession {
    pub fn new(session_id: u64, max_height: u32) -> Self {
        let clamped = max_height.clamp(MIN_CAPTURE_DIM, 32_000);
        Self {
            session_id,
            requested_max_height: clamped,
            effective_max_height: clamped,
            width: 0,
            frame_height: 0,
            body_rgb: Vec::new(),
            footer_rgb: Vec::new(),
            active_footer: 0,
            prev_feat: None,
            frames: 0,
        }
    }

    pub fn session_id(&self) -> u64 {
        self.session_id
    }

    pub fn total_height(&self) -> u32 {
        if self.width == 0 {
            return 0;
        }
        let row_bytes = self.width * 3;
        ((self.body_rgb.len() + self.footer_rgb.len()) / row_bytes) as u32
    }

    /// Feeds a top-down 32-bit BGRA frame into the stitching session with strict bounds validation.
    pub fn push_bgra(
        &mut self,
        bgra: &[u8],
        width: u32,
        height: u32,
        stride: u32,
        include_preview: bool,
    ) -> Result<ScrollTickResult, String> {
        if width < MIN_CAPTURE_DIM || height < MIN_CAPTURE_DIM {
            return Err("长截图选区过小（至少 48×48）".to_string());
        }
        let w = width as usize;
        let h = height as usize;
        let min_stride = w
            .checked_mul(4)
            .ok_or_else(|| "长截图宽度溢出".to_string())?;
        let stride_bytes = stride as usize;
        if stride_bytes < min_stride {
            return Err("帧行步长小于图像宽度".to_string());
        }
        let required_bytes = stride_bytes
            .checked_mul(h)
            .ok_or_else(|| "帧缓冲区尺寸溢出".to_string())?;
        if bgra.len() < required_bytes {
            return Err("帧缓冲区长度不足".to_string());
        }

        // First frame initializes session geometry and copies only up to effective_max_height.
        if self.prev_feat.is_none() {
            let pixel_cap_h = (MAX_TOTAL_STITCH_PIXELS / u64::from(width)).clamp(
                u64::from(MIN_CAPTURE_DIM),
                u64::from(self.requested_max_height),
            ) as u32;
            self.effective_max_height = self.requested_max_height.min(pixel_cap_h);
            self.width = w;
            self.frame_height = h;

            let feat = FrameFeatures::from_bgra(bgra, w, h, stride_bytes);
            let keep_rows = h.min(self.effective_max_height as usize);
            self.body_rgb.clear();
            convert_bgra_rows_to_rgb(bgra, w, stride_bytes, 0, keep_rows, &mut self.body_rgb);
            self.footer_rgb.clear();
            self.active_footer = 0;
            self.prev_feat = Some(feat);
            self.frames = 1;

            let hit_limit = self.total_height() >= self.effective_max_height;
            let preview = if include_preview {
                self.render_preview_png_b64().ok()
            } else {
                None
            };
            return Ok(ScrollTickResult {
                status: if hit_limit {
                    "limit_reached".to_string()
                } else {
                    "initialized".to_string()
                },
                session_id: self.session_id,
                width,
                height: self.total_height(),
                added_rows: keep_rows as u32,
                frames: self.frames,
                preview_png_b64: preview,
            });
        }

        if w != self.width || h != self.frame_height {
            return Err("滚动过程中选区尺寸发生变化".to_string());
        }

        // Already at cap: zero-copy fast path without touching BGRA pixels.
        if self.total_height() >= self.effective_max_height {
            return Ok(ScrollTickResult {
                status: "limit_reached".to_string(),
                session_id: self.session_id,
                width,
                height: self.total_height(),
                added_rows: 0,
                frames: self.frames,
                preview_png_b64: None,
            });
        }

        let curr_feat = FrameFeatures::from_bgra(bgra, w, h, stride_bytes);
        let prev_feat = self.prev_feat.as_ref().unwrap();
        let row_bytes = w * 3;

        // 1. Detect sticky top/bottom regions (tolerant to small localized changes like clocks/badges in footer).
        let max_top = (h * 40) / 100;
        let max_bottom = (h * 35) / 100;
        let static_top = detect_static_top(prev_feat, &curr_feat, max_top);
        let static_bottom =
            detect_static_bottom_tolerant(prev_feat, &curr_feat, max_bottom, self.active_footer);

        if static_top + static_bottom + 24 >= h {
            return Ok(ScrollTickResult {
                status: "unchanged".to_string(),
                session_id: self.session_id,
                width,
                height: self.total_height(),
                added_rows: 0,
                frames: self.frames,
                preview_png_b64: None,
            });
        }

        let eff_footer = if footer_remains_sticky(prev_feat, &curr_feat, self.active_footer) {
            self.active_footer
        } else {
            static_bottom
        };

        let band_top = static_top;
        let band_bottom = h.saturating_sub(eff_footer);
        if band_bottom <= band_top + 24 {
            return Ok(ScrollTickResult {
                status: "unchanged".to_string(),
                session_id: self.session_id,
                width,
                height: self.total_height(),
                added_rows: 0,
                frames: self.frames,
                preview_png_b64: None,
            });
        }

        // 2. Match scroll displacement (includes 0, small 1..=3px, reverse scroll, and 1px-resolution full scan).
        match find_scroll_displacement(prev_feat, &curr_feat, band_top, band_bottom) {
            MatchOutcome::Unchanged => Ok(ScrollTickResult {
                status: "unchanged".to_string(),
                session_id: self.session_id,
                width,
                height: self.total_height(),
                added_rows: 0,
                frames: self.frames,
                preview_png_b64: None,
            }),
            MatchOutcome::AmbiguousOrTooFast => {
                // Retain last reliable reference frame so user can scroll back and recover cleanly.
                Ok(ScrollTickResult {
                    status: "too_fast".to_string(),
                    session_id: self.session_id,
                    width,
                    height: self.total_height(),
                    added_rows: 0,
                    frames: self.frames,
                    preview_png_b64: None,
                })
            }
            MatchOutcome::Downward(dy) => {
                // A changing border can sit just above the static footer on the
                // very first scroll. Verify that boundary against the translated
                // content before permanently committing the seam.
                let band_bottom = if eff_footer > 0 {
                    refine_footer_boundary(prev_feat, &curr_feat, band_bottom, dy)
                } else {
                    band_bottom
                };
                let footer = h - band_bottom;
                if footer > self.active_footer {
                    let trim = (footer - self.active_footer) * row_bytes;
                    self.body_rgb.truncate(self.body_rgb.len() - trim);
                } else if footer < self.active_footer {
                    let flush = (self.active_footer - footer) * row_bytes;
                    self.body_rgb.extend_from_slice(&self.footer_rgb[..flush]);
                }
                self.active_footer = footer;

                // Enforce strict budget: body_rows + active_footer <= effective_max_height (R-04).
                let max_body_rows =
                    (self.effective_max_height as usize).saturating_sub(self.active_footer);
                let current_body_rows = self.body_rgb.len() / row_bytes;
                if current_body_rows > max_body_rows {
                    self.body_rgb.truncate(max_body_rows * row_bytes);
                }
                let remaining_body_rows =
                    max_body_rows.saturating_sub(self.body_rgb.len() / row_bytes);
                let append_rows = dy.min(remaining_body_rows);

                if append_rows > 0 {
                    let src_start_row = band_bottom - dy;
                    let src_end_row = src_start_row + append_rows;
                    convert_bgra_rows_to_rgb(
                        bgra,
                        w,
                        stride_bytes,
                        src_start_row,
                        src_end_row,
                        &mut self.body_rgb,
                    );
                }

                // Refresh sticky footer rows directly from current frame.
                self.footer_rgb.clear();
                if self.active_footer > 0 {
                    let footer_start = h - self.active_footer;
                    convert_bgra_rows_to_rgb(
                        bgra,
                        w,
                        stride_bytes,
                        footer_start,
                        h,
                        &mut self.footer_rgb,
                    );
                }

                self.prev_feat = Some(curr_feat);
                self.frames += 1;

                let hit_limit = self.total_height() >= self.effective_max_height;
                let preview = if include_preview && (!hit_limit || append_rows > 0) {
                    self.render_preview_png_b64().ok()
                } else {
                    None
                };
                Ok(ScrollTickResult {
                    status: if hit_limit {
                        "limit_reached".to_string()
                    } else {
                        "stitched".to_string()
                    },
                    session_id: self.session_id,
                    width,
                    height: self.total_height(),
                    added_rows: append_rows as u32,
                    frames: self.frames,
                    preview_png_b64: preview,
                })
            }
        }
    }

    /// Streams the assembled RGB24 image row-by-row directly into `writer` with ZERO full-image
    /// footer copy and explicit PNG stream finish + underlying writer flush error checking (P1-4c / 4K peak RAM).
    pub fn write_png_to_writer<W: Write>(&self, writer: W) -> Result<(), String> {
        if self.width == 0 || self.body_rgb.is_empty() {
            return Err("尚未捕获到有效画面".to_string());
        }
        let width = self.width as u32;
        let height = self.total_height();
        let row_bytes = self.width * 3;

        let mut buf_writer = BufWriter::with_capacity(64 * 1024, writer);
        {
            let mut encoder = png::Encoder::new(&mut buf_writer, width, height);
            encoder.set_color(png::ColorType::Rgb);
            encoder.set_depth(png::BitDepth::Eight);
            encoder.set_compression(png::Compression::Fast);
            encoder.set_filter(png::Filter::Sub);

            let mut png_writer = encoder
                .write_header()
                .map_err(|e| format!("写入长截图 PNG 头失败: {e}"))?;
            {
                let mut stream = png_writer
                    .stream_writer_with_size(64 * 1024)
                    .map_err(|e| format!("初始化长截图 PNG 流失败: {e}"))?;

                let chunk_bytes = row_bytes.saturating_mul(16).max(row_bytes);
                for chunk in self.body_rgb.chunks(chunk_bytes) {
                    stream
                        .write_all(chunk)
                        .map_err(|e| format!("编码长截图正文失败: {e}"))?;
                }
                for chunk in self.footer_rgb.chunks(chunk_bytes) {
                    stream
                        .write_all(chunk)
                        .map_err(|e| format!("编码长截图页脚失败: {e}"))?;
                }
                stream
                    .finish()
                    .map_err(|e| format!("完成长截图 PNG 压缩流失败: {e}"))?;
            }
            png_writer
                .finish()
                .map_err(|e| format!("写入长截图 PNG 尾块失败: {e}"))?;
        }
        buf_writer
            .flush()
            .map_err(|e| format!("刷新长截图文件缓冲失败: {e}"))?;
        Ok(())
    }

    /// Streams the assembled RGB24 image directly into a temp PNG file without consuming `self`,
    /// so if disk write, encoding, or final flush fails, the session remains intact for retry and partial files are removed.
    pub fn write_to_temp_png(&self) -> Result<ScrollFinishResult, String> {
        if self.width == 0 || self.body_rgb.is_empty() {
            return Err("尚未捕获到有效画面".to_string());
        }
        let width = self.width as u32;
        let height = self.total_height();
        let frames = self.frames;

        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let out_path = std::env::temp_dir().join(format!(
            "pinclip_scroll_{}_{}_{nanos}.png",
            std::process::id(),
            self.session_id
        ));

        let encode_res = (|| -> Result<(), String> {
            let file = File::create(&out_path).map_err(|e| format!("创建长截图文件失败: {e}"))?;
            self.write_png_to_writer(file)
        })();

        if let Err(err) = encode_res {
            let _ = fs::remove_file(&out_path);
            return Err(err);
        }

        Ok(ScrollFinishResult {
            png_path: out_path.to_string_lossy().to_string(),
            width,
            height,
            frames,
        })
    }

    fn render_preview_png_b64(&self) -> Result<String, String> {
        let total_h = self.total_height() as usize;
        if self.width == 0 || total_h == 0 {
            return Err("empty".to_string());
        }

        let row_bytes = self.width * 3;
        let body_rows = self.body_rgb.len() / row_bytes;
        let scale_w = f64::from(PREVIEW_MAX_WIDTH) / (self.width as f64);
        let scale_h = f64::from(PREVIEW_MAX_HEIGHT) / (total_h as f64);
        let scale = scale_w.min(scale_h).min(1.0);
        let out_w = ((self.width as f64 * scale).round() as usize).max(16);
        let out_h = ((total_h as f64 * scale).round() as usize).max(16);

        let mut thumb = vec![0u8; out_w * out_h * 3];
        for dy in 0..out_h {
            let sy = (dy * total_h) / out_h;
            let src_row = if sy < body_rows {
                &self.body_rgb[sy * row_bytes..(sy + 1) * row_bytes]
            } else {
                let footer_rows = self.footer_rgb.len() / row_bytes;
                let fy = (sy - body_rows).min(footer_rows.saturating_sub(1));
                &self.footer_rgb[fy * row_bytes..(fy + 1) * row_bytes]
            };
            let dst_row = &mut thumb[dy * out_w * 3..(dy + 1) * out_w * 3];
            for dx in 0..out_w {
                let sx = ((dx * self.width) / out_w).min(self.width - 1) * 3;
                let di = dx * 3;
                dst_row[di] = src_row[sx];
                dst_row[di + 1] = src_row[sx + 1];
                dst_row[di + 2] = src_row[sx + 2];
            }
        }

        let mut png_bytes = Vec::with_capacity(out_w * out_h);
        {
            let cursor = std::io::Cursor::new(&mut png_bytes);
            let encoder =
                PngEncoder::new_with_quality(cursor, CompressionType::Fast, PngFilter::NoFilter);
            encoder
                .write_image(&thumb, out_w as u32, out_h as u32, ColorType::Rgb8.into())
                .map_err(|e| e.to_string())?;
        }
        Ok(base64::engine::general_purpose::STANDARD.encode(&png_bytes))
    }
}

enum MatchOutcome {
    Unchanged,
    Downward(usize),
    AmbiguousOrTooFast,
}

// Keep the row-number gutter meaningful even when the rest of a list repeats.
fn static_row(prev: &FrameFeatures, curr: &FrameFeatures, y: usize) -> bool {
    let a = prev.full_row(y);
    let b = curr.full_row(y);
    let gutter = prev.left_gutter_cols;
    row_mad(a, b) <= STATIC_ROW_MAD_THRESHOLD
        && row_mad(&a[..gutter], &b[..gutter]) <= STATIC_ROW_MAD_THRESHOLD
}

fn refine_footer_boundary(
    prev: &FrameFeatures,
    curr: &FrameFeatures,
    bottom: usize,
    dy: usize,
) -> usize {
    let moved =
        |y: usize| row_mad(prev.full_row(y), curr.full_row(y - dy)) <= STATIC_ROW_MAD_THRESHOLD;
    // Extend by at most the same three changed rows allowed inside a footer.
    // Require a run of real translated rows immediately above the new boundary.
    let mut edge = bottom;
    while edge > dy + 3 && bottom - edge < 3 && !moved(edge - 1) {
        edge -= 1;
    }
    if edge >= dy + 3 && (edge - 3..edge).all(moved) {
        edge
    } else {
        bottom
    }
}

fn detect_static_top(prev: &FrameFeatures, curr: &FrameFeatures, max_rows: usize) -> usize {
    let mut y = 0usize;
    while y < max_rows {
        if !static_row(prev, curr, y) {
            break;
        }
        y += 1;
    }
    if y >= 8 {
        y
    } else {
        0
    }
}

/// Scans upward from the bottom edge to locate a sticky footer.
/// Tolerates small localized changes (up to 3 rows, e.g. a live timestamp, divider, or indicator
/// anywhere inside a footer — top, middle, or bottom) when backed by static rows above it (R-03 / P1-2).
fn detect_static_bottom_tolerant(
    prev: &FrameFeatures,
    curr: &FrameFeatures,
    max_rows: usize,
    prev_footer: usize,
) -> usize {
    let h = prev.height;
    let scan_limit = max_rows.max(prev_footer).min((h * 35) / 100);
    let mut changed_budget = 3usize;
    let mut consecutive_changed = 0usize;
    let mut total_static = 0usize;
    let mut static_since_gap = 0usize;
    let mut in_post_gap = false;

    let mut committed_total = 0usize;
    let mut committed_static = 0usize;

    for total in 0..scan_limit {
        let y = h - 1 - total;
        if static_row(prev, curr, y) {
            total_static += 1;
            consecutive_changed = 0;
            if in_post_gap {
                static_since_gap += 1;
                if static_since_gap >= 2 {
                    in_post_gap = false;
                    committed_total = total + 1;
                    committed_static = total_static;
                }
            } else {
                committed_total = total + 1;
                committed_static = total_static;
            }
        } else {
            consecutive_changed += 1;
            if changed_budget == 0 || consecutive_changed > 3 {
                break;
            }
            changed_budget -= 1;
            in_post_gap = true;
            static_since_gap = 0;
        }
    }

    if committed_total >= 8 && committed_static * 5 >= committed_total * 4 {
        committed_total
    } else {
        0
    }
}

/// Checks whether a previously confirmed sticky footer of height `footer_h` is still sticky:
/// allows up to 3 localized changed rows anywhere inside the footer (including its top row 0,
/// middle row, or bottom row) as long as >= 80% of the footer rows stayed static (P1-2).
fn footer_remains_sticky(prev: &FrameFeatures, curr: &FrameFeatures, footer_h: usize) -> bool {
    if footer_h < 8 || footer_h >= prev.height {
        return false;
    }
    let start_y = prev.height - footer_h;
    let mut static_rows = 0usize;
    for y in start_y..prev.height {
        if static_row(prev, curr, y) {
            static_rows += 1;
        }
    }
    let changed_rows = footer_h.saturating_sub(static_rows);
    changed_rows <= 3 && static_rows * 5 >= footer_h * 4
}

fn find_scroll_displacement(
    prev: &FrameFeatures,
    curr: &FrameFeatures,
    band_top: usize,
    band_bottom: usize,
) -> MatchOutcome {
    let band_h = band_bottom - band_top;
    let min_overlap = (band_h / 4).clamp(16, 36).min(band_h.saturating_sub(4));
    if band_h <= min_overlap + 1 {
        return MatchOutcome::Unchanged;
    }

    // Score zero displacement (unchanged) across the full band first.
    let zero_score = verify_signed_score(prev, curr, band_top, band_bottom, 0);
    if zero_score <= 1.0 {
        return MatchOutcome::Unchanged;
    }

    // Search the ENTIRE valid overlap range in BOTH directions (solves P1-1 large step & rollback, R-02, R-05).
    let max_down = band_h.saturating_sub(min_overlap).min((band_h * 82) / 100);
    let max_up = band_h.saturating_sub(min_overlap).min((band_h * 55) / 100);
    if max_down == 0 {
        return MatchOutcome::Unchanged;
    }

    // 1. Exhaustive 1px-resolution coarse full-overlap scan in BOTH directions.
    let mut down_cands: Vec<(usize, f32)> = Vec::with_capacity(16);
    for d in 1..=max_down {
        let s = coarse_overlap_mad(prev, curr, band_top, band_bottom, d as isize);
        insert_top_k(&mut down_cands, d, s, 14);
    }

    let mut up_cands: Vec<(usize, f32)> = Vec::with_capacity(10);
    for u in 1..=max_up {
        let s = coarse_overlap_mad(prev, curr, band_top, band_bottom, -(u as isize));
        insert_top_k(&mut up_cands, u, s, 8);
    }

    // 2. Full-feature multi-strip verification across zero, downward (±1px + small 1..=4), and upward (±1px + 1..=4).
    let mut verified: Vec<(isize, f32)> = Vec::with_capacity(72);
    verified.push((0, zero_score));

    let mut tested_down = vec![false; max_down + 1];
    for (d, slot) in tested_down
        .iter_mut()
        .enumerate()
        .take(max_down.min(4) + 1)
        .skip(1)
    {
        *slot = true;
        let s = verify_signed_score(prev, curr, band_top, band_bottom, d as isize);
        verified.push((d as isize, s));
    }
    for &(cand_dy, _) in &down_cands {
        let lo = cand_dy.saturating_sub(1).max(1);
        let hi = (cand_dy + 1).min(max_down);
        for (d, slot) in tested_down.iter_mut().enumerate().take(hi + 1).skip(lo) {
            if *slot {
                continue;
            }
            *slot = true;
            let s = verify_signed_score(prev, curr, band_top, band_bottom, d as isize);
            verified.push((d as isize, s));
        }
    }

    let mut tested_up = vec![false; max_up + 1];
    for (u, slot) in tested_up
        .iter_mut()
        .enumerate()
        .take(max_up.min(4) + 1)
        .skip(1)
    {
        *slot = true;
        let s = verify_signed_score(prev, curr, band_top, band_bottom, -(u as isize));
        verified.push((-(u as isize), s));
    }
    for &(cand_up, _) in &up_cands {
        let lo = cand_up.saturating_sub(1).max(1);
        let hi = (cand_up + 1).min(max_up);
        for (u, slot) in tested_up.iter_mut().enumerate().take(hi + 1).skip(lo) {
            if *slot {
                continue;
            }
            *slot = true;
            let s = verify_signed_score(prev, curr, band_top, band_bottom, -(u as isize));
            verified.push((-(u as isize), s));
        }
    }

    // Low-confidence fallback: check remaining downward offsets if coarse scan missed a subtle cue.
    let best_initial = verified.iter().map(|&(_, s)| s).fold(f32::MAX, f32::min);
    if best_initial > 4.0 && max_down <= 1600 {
        for (d, slot) in tested_down
            .iter_mut()
            .enumerate()
            .take(max_down + 1)
            .skip(1)
        {
            if *slot {
                continue;
            }
            *slot = true;
            let s = verify_signed_score(prev, curr, band_top, band_bottom, d as isize);
            if s < 12.0 {
                verified.push((d as isize, s));
            }
        }
    }

    verified.sort_by(|a, b| a.1.total_cmp(&b.1));
    let Some(&(best_signed_dy, best_score)) = verified.first() else {
        return MatchOutcome::AmbiguousOrTooFast;
    };

    // Reject weak matches (including out-of-range periodic aliases where localized gutter strips diverge).
    if best_score > 7.0 {
        return MatchOutcome::AmbiguousOrTooFast;
    }

    // If zero or upward rollback explains the frame best, do NOT append downward rows and keep prev_feat intact.
    if best_signed_dy <= 0 {
        return MatchOutcome::Unchanged;
    }

    // Ambiguity check across ALL distinct signed displacements (downward, zero, AND upward!).
    let second_distinct = verified
        .iter()
        .find(|&&(d, _)| d.abs_diff(best_signed_dy) >= 6)
        .map(|&(_, s)| s)
        .unwrap_or(f32::MAX);
    if second_distinct <= best_score * 1.18 + 0.15 {
        return MatchOutcome::AmbiguousOrTooFast;
    }

    MatchOutcome::Downward(best_signed_dy as usize)
}

/// Fast 1px-resolution coarse MAD across evenly spaced rows spanning the ENTIRE overlapping region.
#[inline]
fn coarse_overlap_mad(
    prev: &FrameFeatures,
    curr: &FrameFeatures,
    band_top: usize,
    band_bottom: usize,
    signed_dy: isize,
) -> f32 {
    let abs_dy = signed_dy.unsigned_abs();
    let overlap = band_bottom.saturating_sub(band_top + abs_dy);
    if overlap == 0 {
        return f32::MAX;
    }
    let step = (overlap / 28).max(1);
    let mut sum = 0.0f32;
    let mut count = 0u32;
    let mut r = 0usize;
    if signed_dy >= 0 {
        while r < overlap {
            sum += row_mad(
                prev.coarse_row(band_top + abs_dy + r),
                curr.coarse_row(band_top + r),
            );
            count += 1;
            r += step;
        }
    } else {
        while r < overlap {
            sum += row_mad(
                prev.coarse_row(band_top + r),
                curr.coarse_row(band_top + abs_dy + r),
            );
            count += 1;
            r += step;
        }
    }
    sum / (count.max(1) as f32)
}

/// Full-width + multi-strip verification score across the ENTIRE overlapping region.
/// Strip 0 isolates the left gutter (`0..8px`), while remaining columns are partitioned into
/// equal strips so narrow column-local cues (line numbers, group bars) decisively distinguish
/// periodic aliases in both downward and upward directions.
fn verify_signed_score(
    prev: &FrameFeatures,
    curr: &FrameFeatures,
    band_top: usize,
    band_bottom: usize,
    signed_dy: isize,
) -> f32 {
    let abs_dy = signed_dy.unsigned_abs();
    let overlap = band_bottom.saturating_sub(band_top + abs_dy);
    if overlap == 0 {
        return f32::MAX;
    }
    let cols = prev.full_cols;
    let gutter_end = prev.left_gutter_cols.min(cols);
    let rest_cols = cols.saturating_sub(gutter_end);
    const BODY_STRIPS: usize = 8;

    let step = (overlap / 96).max(1);
    let mut total_diff: u64 = 0;
    let mut gutter_diff: u64 = 0;
    let mut strip_diffs = [0u64; BODY_STRIPS];
    let mut count: u64 = 0;

    let mut r = 0usize;
    while r < overlap {
        let (p_row, c_row) = if signed_dy >= 0 {
            (
                prev.full_row(band_top + abs_dy + r),
                curr.full_row(band_top + r),
            )
        } else {
            (
                prev.full_row(band_top + r),
                curr.full_row(band_top + abs_dy + r),
            )
        };

        let mut g_sum = 0u64;
        for i in 0..gutter_end {
            g_sum += u64::from(p_row[i].abs_diff(c_row[i]));
        }
        gutter_diff += g_sum;
        total_diff += g_sum;

        if rest_cols > 0 {
            for (s, slot) in strip_diffs.iter_mut().enumerate() {
                let lo = gutter_end + (s * rest_cols) / BODY_STRIPS;
                let hi = gutter_end + ((s + 1) * rest_cols) / BODY_STRIPS;
                let mut s_sum = 0u64;
                for i in lo..hi {
                    s_sum += u64::from(p_row[i].abs_diff(c_row[i]));
                }
                *slot += s_sum;
                total_diff += s_sum;
            }
        }

        count += 1;
        r += step;
    }

    if count == 0 {
        return f32::MAX;
    }

    let full_mad = (total_diff as f32) / ((count * cols as u64) as f32);
    let mut worst_strip_mad = (gutter_diff as f32) / ((count * gutter_end.max(1) as u64) as f32);
    if rest_cols > 0 {
        for (s, &s_diff) in strip_diffs.iter().enumerate() {
            let lo = (s * rest_cols) / BODY_STRIPS;
            let hi = ((s + 1) * rest_cols) / BODY_STRIPS;
            let width_s = hi.saturating_sub(lo);
            if width_s > 0 {
                let s_mad = (s_diff as f32) / ((count * width_s as u64) as f32);
                if s_mad > worst_strip_mad {
                    worst_strip_mad = s_mad;
                }
            }
        }
    }

    full_mad + 0.45 * worst_strip_mad
}

fn insert_top_k(list: &mut Vec<(usize, f32)>, dy: usize, score: f32, k: usize) {
    if list.len() < k {
        list.push((dy, score));
        list.sort_by(|a, b| a.1.total_cmp(&b.1));
    } else if score < list[k - 1].1 {
        list[k - 1] = (dy, score);
        list.sort_by(|a, b| a.1.total_cmp(&b.1));
    }
}

// MARK: - Per-Handle Session Manager (isolated per PinClipCore handle, 0 idle RAM)

pub struct ScrollSessionManager {
    next_id: AtomicU64,
    active: Mutex<Option<ScrollStitchSession>>,
}

impl Default for ScrollSessionManager {
    fn default() -> Self {
        Self::new()
    }
}

impl ScrollSessionManager {
    pub fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            active: Mutex::new(None),
        }
    }

    pub fn start(&self, max_height: Option<u32>) -> Result<ScrollStartResult, String> {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let session = ScrollStitchSession::new(id, max_height.unwrap_or(DEFAULT_MAX_STITCH_HEIGHT));
        let resolved_max = session.requested_max_height;
        let mut guard = self
            .active
            .lock()
            .map_err(|_| "长截图状态锁异常".to_string())?;
        *guard = Some(session);
        Ok(ScrollStartResult {
            session_id: id,
            max_height: resolved_max,
        })
    }

    pub fn push_bgra(
        &self,
        expected_session_id: Option<u64>,
        bgra: &[u8],
        width: u32,
        height: u32,
        stride: u32,
        include_preview: bool,
    ) -> Result<ScrollTickResult, String> {
        let mut guard = self
            .active
            .lock()
            .map_err(|_| "长截图状态锁异常".to_string())?;
        let session = guard
            .as_mut()
            .ok_or_else(|| "当前没有进行中的长截图会话".to_string())?;
        if let Some(req_id) = expected_session_id {
            if session.session_id() != req_id {
                return Err("scroll_session_stale".to_string());
            }
        }
        session.push_bgra(bgra, width, height, stride, include_preview)
    }

    /// Exports the active session to a temp PNG. Only consumes the session AFTER writing succeeds,
    /// so any disk/encoding failure leaves the session intact for retry.
    pub fn finish(&self, expected_session_id: Option<u64>) -> Result<ScrollFinishResult, String> {
        let mut guard = self
            .active
            .lock()
            .map_err(|_| "长截图状态锁异常".to_string())?;
        let session = guard
            .as_ref()
            .ok_or_else(|| "当前没有进行中的长截图会话".to_string())?;
        if let Some(req_id) = expected_session_id {
            if session.session_id() != req_id {
                return Err("scroll_session_stale".to_string());
            }
        }
        let result = session.write_to_temp_png()?;
        *guard = None;
        Ok(result)
    }

    pub fn cancel(&self, expected_session_id: Option<u64>) {
        if let Ok(mut guard) = self.active.lock() {
            let should_clear = match (guard.as_ref(), expected_session_id) {
                (Some(s), Some(req_id)) => s.session_id() == req_id,
                (Some(_), None) => true,
                (None, _) => false,
            };
            if should_clear {
                *guard = None;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Simple deterministic PRNG matching repeatable high-frequency noise for R-03..R-05.
    fn make_random_bgra_doc(width: usize, height: usize, seed: u64) -> Vec<u8> {
        let mut state = seed;
        let mut out = vec![255u8; width * height * 4];
        for px in out.as_chunks_mut::<4>().0 {
            state = state
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            let v1 = ((state >> 32) & 0xFF) as u8;
            let v2 = ((state >> 40) & 0xFF) as u8;
            let v3 = ((state >> 48) & 0xFF) as u8;
            px[0] = v1;
            px[1] = v2;
            px[2] = v3;
            px[3] = 255;
        }
        out
    }

    #[allow(clippy::too_many_arguments)]
    fn bgra_viewport_from_doc(
        doc_bgra: &[u8],
        width: usize,
        scroll_y: usize,
        view_h: usize,
        sticky_top: usize,
        sticky_bottom: usize,
        footer_gray: u8,
        footer_last_row_gray: Option<u8>,
    ) -> Vec<u8> {
        let stride = width * 4;
        let mut frame = vec![255u8; stride * view_h];
        let content_h = view_h - sticky_top - sticky_bottom;

        for y in 0..sticky_top {
            for x in 0..width {
                let o = y * stride + x * 4;
                frame[o] = 62;
                frame[o + 1] = 38;
                frame[o + 2] = 28;
            }
        }
        for y in 0..content_h {
            let src = (scroll_y + y) * stride;
            let dst = (sticky_top + y) * stride;
            frame[dst..dst + stride].copy_from_slice(&doc_bgra[src..src + stride]);
        }
        for y in (view_h - sticky_bottom)..view_h {
            let g = if y == view_h - 1 {
                footer_last_row_gray.unwrap_or(footer_gray)
            } else {
                footer_gray
            };
            for x in 0..width {
                let o = y * stride + x * 4;
                frame[o] = g;
                frame[o + 1] = g;
                frame[o + 2] = g;
            }
        }
        frame
    }

    fn load_png_rgb(path: &str) -> (u32, u32, Vec<u8>) {
        let img = image::open(path).unwrap().to_rgb8();
        let (w, h) = img.dimensions();
        (w, h, img.into_raw())
    }

    #[test]
    fn r01_periodic_body_with_left_gutter_distinguishes_groups() {
        // R-01: 240x256, repeating every 32 rows, left 8 cols = floor(y/32)*16, body = (y%32)*8, offsets 0, 40, 80.
        let w = 240usize;
        let view_h = 256usize;
        let doc_h = 600usize;
        let mut doc = vec![255u8; w * doc_h * 4];
        for y in 0..doc_h {
            let body_g = ((y % 32) * 8) as u8;
            let left_g = ((y / 32) * 16) as u8;
            for x in 0..w {
                let g = if x < 8 { left_g } else { body_g };
                let o = (y * w + x) * 4;
                doc[o] = g;
                doc[o + 1] = g;
                doc[o + 2] = g;
            }
        }

        let mut session = ScrollStitchSession::new(1, 10_000);
        for (idx, &sy) in [0usize, 40, 80].iter().enumerate() {
            let frame = bgra_viewport_from_doc(&doc, w, sy, view_h, 0, 0, 0, None);
            let res = session
                .push_bgra(&frame, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            assert_eq!(
                res.status,
                if idx == 0 { "initialized" } else { "stitched" }
            );
        }
        let fin = session.write_to_temp_png().unwrap();
        let (pw, ph, rgb) = load_png_rgb(&fin.png_path);
        let _ = fs::remove_file(&fin.png_path);
        assert_eq!((pw, ph), (240, 336));
        for y in 0..336 {
            let expected_left = ((y / 32) * 16) as u8;
            let expected_body = ((y % 32) * 8) as u8;
            assert_eq!(
                rgb[(y * w + 2) * 3],
                expected_left,
                "left gutter mismatch at row {y}"
            );
            assert_eq!(
                rgb[(y * w + 60) * 3],
                expected_body,
                "body mismatch at row {y}"
            );
        }

        // Purely periodic (NO distinguishing left gutter) must pause instead of mis-stitching.
        let mut pure_doc = vec![255u8; w * doc_h * 4];
        for y in 0..doc_h {
            let g = ((y % 32) * 8) as u8;
            for x in 0..w {
                let o = (y * w + x) * 4;
                pure_doc[o] = g;
                pure_doc[o + 1] = g;
                pure_doc[o + 2] = g;
            }
        }
        let mut pure_session = ScrollStitchSession::new(2, 10_000);
        let f0 = bgra_viewport_from_doc(&pure_doc, w, 0, view_h, 0, 0, 0, None);
        let f1 = bgra_viewport_from_doc(&pure_doc, w, 40, view_h, 0, 0, 0, None);
        pure_session
            .push_bgra(&f0, w as u32, view_h as u32, (w * 4) as u32, false)
            .unwrap();
        let r1 = pure_session
            .push_bgra(&f1, w as u32, view_h as u32, (w * 4) as u32, false)
            .unwrap();
        assert_eq!(
            r1.status, "too_fast",
            "purely periodic pattern must pause on ambiguity"
        );
    }

    #[test]
    fn r02_small_2px_scroll_steps_stitch_exact_106_rows() {
        // R-02: 240x100, row y has gray 2*y, offsets 0, 2, 4, 6 -> exact 106 rows, zero duplicates.
        let w = 240usize;
        let view_h = 100usize;
        let doc_h = 120usize;
        let mut doc = vec![255u8; w * doc_h * 4];
        for y in 0..doc_h {
            let g = (y * 2) as u8;
            for x in 0..w {
                let o = (y * w + x) * 4;
                doc[o] = g;
                doc[o + 1] = g;
                doc[o + 2] = g;
            }
        }

        let mut session = ScrollStitchSession::new(1, 10_000);
        for &sy in &[0usize, 2, 4, 6] {
            let frame = bgra_viewport_from_doc(&doc, w, sy, view_h, 0, 0, 0, None);
            let res = session
                .push_bgra(&frame, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            assert_eq!(res.height, (view_h + sy) as u32);
        }
        let fin = session.write_to_temp_png().unwrap();
        let (_, ph, rgb) = load_png_rgb(&fin.png_path);
        let _ = fs::remove_file(&fin.png_path);
        assert_eq!(ph, 106);
        for y in 0..106 {
            assert_eq!(rgb[(y * w + 40) * 3], (y * 2) as u8, "row {y} mismatch");
        }
    }

    #[test]
    fn r03_sticky_footer_with_single_changed_row_preserves_exact_pixels() {
        // R-03: 240x360, sticky bottom 20 rows (gray 128), offsets 0, 80, 160, 240.
        // Starting at offset 160, only the bottom-most footer row changes from 128 to 60.
        let w = 240usize;
        let view_h = 360usize;
        let footer = 20usize;
        let content_h = view_h - footer;
        let doc = make_random_bgra_doc(w, 1200, 42);

        let mut session = ScrollStitchSession::new(1, 10_000);
        let cases: [(usize, u8); 4] = [(0, 128), (80, 128), (160, 60), (240, 60)];
        for (idx, &(sy, last_row_g)) in cases.iter().enumerate() {
            let frame =
                bgra_viewport_from_doc(&doc, w, sy, view_h, 0, footer, 128, Some(last_row_g));
            let res = session
                .push_bgra(&frame, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            assert_eq!(
                res.status,
                if idx == 0 { "initialized" } else { "stitched" }
            );
            assert_eq!(res.height, (view_h + sy) as u32);
        }

        let fin = session.write_to_temp_png().unwrap();
        let (pw, ph, rgb) = load_png_rgb(&fin.png_path);
        let _ = fs::remove_file(&fin.png_path);
        assert_eq!((pw, ph), (240, 600));

        // Verify all 580 body rows match ground truth pixel-for-pixel (including rows 420..439 & 500..519!)
        for y in 0..(content_h + 240) {
            for x in 0..w {
                let d_off = (y * w + x) * 4;
                let p_off = (y * w + x) * 3;
                assert_eq!(
                    [rgb[p_off], rgb[p_off + 1], rgb[p_off + 2]],
                    [doc[d_off + 2], doc[d_off + 1], doc[d_off]],
                    "body pixel mismatch at ({x}, {y})"
                );
            }
        }
        // Verify footer appears exactly once at rows 580..600 with updated last row = 60.
        for y in 580..599 {
            assert_eq!(rgb[(y * w + 50) * 3], 128, "footer row {y}");
        }
        assert_eq!(rgb[(599 * w + 50) * 3], 60, "footer last row 599");
    }

    #[test]
    fn r04_max_height_strictly_enforced_with_footer_and_oversized_first_frame() {
        let w = 240usize;
        let doc = make_random_bgra_doc(w, 1200, 99);

        // Case 1: max_height 512, first frame 480, sticky footer 40 (black), scroll 64 -> must cap at 512!
        let mut s1 = ScrollStitchSession::new(1, 512);
        let f0 = bgra_viewport_from_doc(&doc, w, 0, 480, 0, 40, 0, None);
        let f1 = bgra_viewport_from_doc(&doc, w, 64, 480, 0, 40, 0, None);
        let r0 = s1
            .push_bgra(&f0, w as u32, 480, (w * 4) as u32, false)
            .unwrap();
        assert_eq!(r0.height, 480);
        let r1 = s1
            .push_bgra(&f1, w as u32, 480, (w * 4) as u32, false)
            .unwrap();
        assert_eq!(r1.status, "limit_reached");
        assert_eq!(r1.height, 512);
        let fin1 = s1.write_to_temp_png().unwrap();
        let (_, ph1, _) = load_png_rgb(&fin1.png_path);
        let _ = fs::remove_file(&fin1.png_path);
        assert_eq!(ph1, 512);

        // Case 2: max_height 512, first frame 600 -> must cap at 512 immediately!
        let mut s2 = ScrollStitchSession::new(2, 512);
        let big = bgra_viewport_from_doc(&doc, w, 0, 600, 0, 0, 0, None);
        let rb = s2
            .push_bgra(&big, w as u32, 600, (w * 4) as u32, false)
            .unwrap();
        assert_eq!(rb.status, "limit_reached");
        assert_eq!(rb.height, 512);
        let fin2 = s2.write_to_temp_png().unwrap();
        let (_, ph2, _) = load_png_rgb(&fin2.png_path);
        let _ = fs::remove_file(&fin2.png_path);
        assert_eq!(ph2, 512);
    }

    #[test]
    fn r05_high_frequency_random_texture_matches_every_offset_60_to_99() {
        // R-05: 240x360 high-frequency random texture, every single displacement in 60..=99 must match exactly.
        let w = 240usize;
        let view_h = 360usize;
        let doc = make_random_bgra_doc(w, 800, 42);
        let f0 = bgra_viewport_from_doc(&doc, w, 0, view_h, 0, 0, 0, None);

        for dy in 60..=99usize {
            let mut session = ScrollStitchSession::new(dy as u64, 10_000);
            session
                .push_bgra(&f0, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            let f1 = bgra_viewport_from_doc(&doc, w, dy, view_h, 0, 0, 0, None);
            let res = session
                .push_bgra(&f1, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            assert_eq!(res.status, "stitched", "R-05 failed to match dy={dy}");
            assert_eq!(
                res.added_rows, dy as u32,
                "R-05 wrong added_rows at dy={dy}"
            );
            assert_eq!(
                res.height,
                (view_h + dy) as u32,
                "R-05 wrong height at dy={dy}"
            );
        }
    }

    #[test]
    fn p1_1_periodic_large_step_and_rollback_sequences() {
        // Exact adversarial sequences from SCROLL_CAPTURE_REVIEW.md P1-1:
        // 240x256 viewport, left 8 cols = floor(y/32)*16, body = (y%32)*8.
        let w = 240usize;
        let view_h = 256usize;
        let doc_h = 600usize;
        let mut doc = vec![255u8; w * doc_h * 4];
        for y in 0..doc_h {
            let body_g = ((y % 32) * 8) as u8;
            let left_g = ((y / 32) * 16) as u8;
            for x in 0..w {
                let g = if x < 8 { left_g } else { body_g };
                let o = (y * w + x) * 4;
                doc[o] = g;
                doc[o + 1] = g;
                doc[o + 2] = g;
            }
        }

        // Even exact multiples of the period move the narrow row-number gutter.
        for delta in [32, 64, 96, 128, 200] {
            let mut s = ScrollStitchSession::new(9, 10_000);
            for y in [0, delta] {
                let f = bgra_viewport_from_doc(&doc, w, y, view_h, 0, 0, 0, None);
                s.push_bgra(&f, w as u32, view_h as u32, (w * 4) as u32, false)
                    .unwrap();
            }
            assert_eq!(s.total_height(), (view_h + delta) as u32, "offset {delta}");
            assert_eq!(s.active_footer, 0, "false footer at offset {delta}");
            for y in 0..view_h + delta {
                assert_eq!(s.body_rgb[y * w * 3], ((y / 32) * 16) as u8);
            }
        }

        // Case A: 0 -> 104 must stitch exact 104 rows -> 360 (never 72 -> 328).
        {
            let mut s = ScrollStitchSession::new(10, 10_000);
            let f0 = bgra_viewport_from_doc(&doc, w, 0, view_h, 0, 0, 0, None);
            let f1 = bgra_viewport_from_doc(&doc, w, 104, view_h, 0, 0, 0, None);
            s.push_bgra(&f0, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            let r1 = s
                .push_bgra(&f1, w as u32, view_h as u32, (w * 4) as u32, false)
                .unwrap();
            assert_eq!(r1.status, "stitched");
            assert_eq!(r1.added_rows, 104);
            assert_eq!(r1.height, 360);
            let fin = s.write_to_temp_png().unwrap();
            let (_, ph, rgb) = load_png_rgb(&fin.png_path);
            let _ = fs::remove_file(&fin.png_path);
            assert_eq!(ph, 360);
            for y in 0..360 {
                assert_eq!(
                    rgb[(y * w + 2) * 3],
                    ((y / 32) * 16) as u8,
                    "Case A gutter row {y}"
                );
                assert_eq!(
                    rgb[(y * w + 60) * 3],
                    ((y % 32) * 8) as u8,
                    "Case A body row {y}"
                );
            }
        }

        // Case B: 0 -> 40 -> 80 -> 120 -> 112 (rollback 8) -> 120 -> 128 => exact 384 rows, 0 duplicates!
        {
            let mut s = ScrollStitchSession::new(11, 10_000);
            let steps: [(usize, &str, u32, u32); 7] = [
                (0, "initialized", 256, 256),
                (40, "stitched", 40, 296),
                (80, "stitched", 40, 336),
                (120, "stitched", 40, 376),
                (112, "unchanged", 0, 376),
                (120, "unchanged", 0, 376),
                (128, "stitched", 8, 384),
            ];
            for &(sy, expected_status, expected_added, expected_h) in &steps {
                let frame = bgra_viewport_from_doc(&doc, w, sy, view_h, 0, 0, 0, None);
                let res = s
                    .push_bgra(&frame, w as u32, view_h as u32, (w * 4) as u32, false)
                    .unwrap();
                assert_eq!(res.status, expected_status, "at offset {sy}");
                assert_eq!(res.added_rows, expected_added, "added_rows at offset {sy}");
                assert_eq!(res.height, expected_h, "height at offset {sy}");
            }
            let fin = s.write_to_temp_png().unwrap();
            let (_, ph, rgb) = load_png_rgb(&fin.png_path);
            let _ = fs::remove_file(&fin.png_path);
            assert_eq!(ph, 384);
            for y in 0..384 {
                assert_eq!(
                    rgb[(y * w + 2) * 3],
                    ((y / 32) * 16) as u8,
                    "Case B gutter row {y}"
                );
                assert_eq!(
                    rgb[(y * w + 60) * 3],
                    ((y % 32) * 8) as u8,
                    "Case B body row {y}"
                );
            }
        }
    }

    #[test]
    fn p1_2_sticky_footer_changed_at_middle_row_9_and_top_row_0() {
        // Exact adversarial sequences from SCROLL_CAPTURE_REVIEW.md P1-2:
        // 240x360 viewport, 20-row sticky footer (rows 0..19), offsets 0 -> 80 -> 160 -> 240.
        let w = 240usize;
        let view_h = 360usize;
        let footer = 20usize;
        let content_h = view_h - footer;
        let doc = make_random_bgra_doc(w, 1200, 42);

        let make_frame = |sy: usize, changed_footer_row: Option<usize>| -> Vec<u8> {
            let mut frame = bgra_viewport_from_doc(&doc, w, sy, view_h, 0, footer, 128, None);
            if let Some(rel_row) = changed_footer_row {
                let y = view_h - footer + rel_row;
                for x in 0..w {
                    let o = (y * w + x) * 4;
                    frame[o] = 60;
                    frame[o + 1] = 60;
                    frame[o + 2] = 60;
                }
            }
            frame
        };

        // A border can change before the first scroll establishes the footer height.
        let scenarios = [(80, 9), (160, 0), (80, 0), (80, 1), (80, 18)];
        for (start_change_offset, rel_row) in scenarios {
            let mut s = ScrollStitchSession::new(20 + rel_row as u64, 10_000);
            for (idx, &sy) in [0usize, 80, 160, 240].iter().enumerate() {
                let changed = if sy >= start_change_offset {
                    Some(rel_row)
                } else {
                    None
                };
                let frame = make_frame(sy, changed);
                let res = s
                    .push_bgra(&frame, w as u32, view_h as u32, (w * 4) as u32, false)
                    .unwrap();
                assert_eq!(
                    res.status,
                    if idx == 0 { "initialized" } else { "stitched" }
                );
                assert_eq!(res.height, (view_h + sy) as u32);
            }
            let fin = s.write_to_temp_png().unwrap();
            let (pw, ph, rgb) = load_png_rgb(&fin.png_path);
            let _ = fs::remove_file(&fin.png_path);
            assert_eq!((pw, ph), (240, 600));

            for y in 0..(content_h + 240) {
                for x in 0..w {
                    let d_off = (y * w + x) * 4;
                    let p_off = (y * w + x) * 3;
                    assert_eq!(
                        [rgb[p_off], rgb[p_off + 1], rgb[p_off + 2]],
                        [doc[d_off + 2], doc[d_off + 1], doc[d_off]],
                        "P1-2 body mismatch at ({x}, {y}) for footer row {rel_row}"
                    );
                }
            }
            for fy in 0..footer {
                let expected_g = if fy == rel_row { 60 } else { 128 };
                let y = content_h + 240 + fy;
                assert_eq!(
                    rgb[(y * w + 50) * 3],
                    expected_g,
                    "P1-2 footer row {fy} mismatch"
                );
            }
        }
    }

    #[test]
    fn p1_4c_writer_flush_error_is_reported_and_preserves_session() {
        struct FailOnFlushWriter;
        impl Write for FailOnFlushWriter {
            fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
                Ok(buf.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Err(std::io::Error::other("simulated flush failure"))
            }
        }

        let mut s = ScrollStitchSession::new(99, 2000);
        let frame = vec![100u8; 64 * 64 * 4];
        s.push_bgra(&frame, 64, 64, 64 * 4, false).unwrap();

        let err = s.write_png_to_writer(FailOnFlushWriter).unwrap_err();
        assert!(
            err.contains("simulated flush failure"),
            "unexpected err: {err}"
        );
        // Session stays intact and can still export cleanly to a valid writer!
        let mut ok_bytes = Vec::new();
        s.write_png_to_writer(&mut ok_bytes).unwrap();
        assert!(ok_bytes.starts_with(&[0x89, b'P', b'N', b'G']));
    }

    #[test]
    fn r07_buffer_bounds_and_padded_stride_validation() {
        let mut session = ScrollStitchSession::new(1, 2000);
        // Undersized stride rejected
        let buf = vec![0u8; 64 * 64 * 4];
        assert!(session.push_bgra(&buf, 64, 64, 64 * 4 - 4, false).is_err());
        // Short buffer rejected
        let short = vec![0u8; 64 * 64 * 4 - 1];
        assert!(session.push_bgra(&short, 64, 64, 64 * 4, false).is_err());
        // Valid padded stride (e.g. +16 bytes alignment per row) accepted
        let padded_stride = 64 * 4 + 16;
        let padded = vec![128u8; padded_stride * 64];
        let res = session
            .push_bgra(&padded, 64, 64, padded_stride as u32, false)
            .unwrap();
        assert_eq!(res.status, "initialized");
        assert_eq!((res.width, res.height), (64, 64));
    }
}
