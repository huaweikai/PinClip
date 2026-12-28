use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use image::{imageops, Rgba, RgbaImage};
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;

use crate::ocr_pack::{self, OcrPackConfig, DET_MODEL_FILE, DICT_FILE, REC_MODEL_FILE};
use crate::ort_runtime;
use crate::packs::ResolvedPack;
use crate::translate::ocr::OcrSpan;

const BORDER_PAD: u32 = 16;
const DET_LIMIT_STANDARD: u32 = 960;
const DET_LIMIT_DETAILED: u32 = 1600;
const REC_IMG_H: u32 = 48;
const REC_MAX_W: u32 = 1280;
const REC_BATCH_SIZE: usize = 8;
const IDLE_UNLOAD_SECS: u64 = 300;

const DET_MEAN: [f32; 3] = [0.485, 0.456, 0.406];
const DET_STD: [f32; 3] = [0.229, 0.224, 0.225];

/// Raw OCR line returned by the local PP-OCR ONNX engine in normalized (0..1) top-left coordinates.
#[derive(Debug, Clone)]
pub(crate) struct OnnxOcrLine {
    pub spans: Vec<OcrSpan>,
    pub text: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy)]
struct PixelBox {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    score: f32,
}

struct LoadedOcr {
    version: String,
    dir: PathBuf,
    det_session: Session,
    det_input_name: String,
    det_output_name: String,
    rec_session: Session,
    rec_input_name: String,
    rec_output_name: String,
    dict: Vec<String>,
    config: OcrPackConfig,
}

struct EngineState {
    loaded: Option<LoadedOcr>,
    last_used: Instant,
    reaper_running: bool,
}

static OCR_ENGINE: OnceLock<Mutex<EngineState>> = OnceLock::new();

fn engine_lock() -> &'static Mutex<EngineState> {
    OCR_ENGINE.get_or_init(|| {
        Mutex::new(EngineState {
            loaded: None,
            last_used: Instant::now(),
            reaper_running: false,
        })
    })
}

fn ensure_idle_reaper(state: &mut EngineState) {
    if state.reaper_running || state.loaded.is_none() {
        return;
    }
    state.reaper_running = true;
    let spawn = std::thread::Builder::new()
        .name("pinclip-ocr-idle".to_string())
        .spawn(|| loop {
            let sleep_dur = {
                let Ok(mut guard) = engine_lock().lock() else {
                    return;
                };
                if guard.loaded.is_none() {
                    guard.reaper_running = false;
                    return;
                }
                let elapsed = guard.last_used.elapsed();
                let ttl = Duration::from_secs(IDLE_UNLOAD_SECS);
                if elapsed >= ttl {
                    guard.loaded = None;
                    guard.reaper_running = false;
                    return;
                }
                (ttl - elapsed).min(Duration::from_secs(15))
            };
            std::thread::sleep(sleep_dur);
        });
    if spawn.is_err() {
        state.reaper_running = false;
    }
}

/// Drops the cached PP-OCR ONNX sessions immediately (used on pack install/remove and idle expiry).
pub fn unload_engine() {
    if let Ok(mut guard) = engine_lock().lock() {
        guard.loaded = None;
    }
}

fn load_dictionary(path: &Path) -> Result<Vec<String>, String> {
    let raw = std::fs::read_to_string(path).map_err(|e| format!("读取 OCR 字典失败: {e}"))?;
    let mut dict = Vec::with_capacity(18_500);
    // Index 0 is reserved for CTC blank token.
    dict.push(String::new());
    for line in raw.lines() {
        let ch = line.trim_end_matches('\r');
        dict.push(ch.to_string());
    }
    // PaddleOCR / RapidOCR appends space at the end when use_space_char=True.
    dict.push(" ".to_string());
    if dict.len() <= 2 {
        return Err("OCR 字典为空".to_string());
    }
    Ok(dict)
}

fn build_session(
    env: &ort::environment::Environment,
    model_path: &Path,
    threads: usize,
) -> Result<(Session, String, String), String> {
    if !model_path.is_file() {
        return Err(format!("缺少 OCR 模型文件: {}", model_path.display()));
    }
    let session = Session::builder(env)
        .map_err(|e| format!("创建 ONNX Session 失败: {e}"))?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(|e| format!("设置 ONNX 优化级别失败: {e}"))?
        .with_intra_threads(threads)
        .map_err(|e| format!("设置 ONNX 线程数失败: {e}"))?
        .with_inter_threads(1)
        .map_err(|e| format!("设置 ONNX 线程数失败: {e}"))?
        .commit_from_file(model_path)
        .map_err(|e| format!("加载 OCR 模型失败 ({}): {e}", model_path.display()))?;

    let input_name = session
        .inputs()
        .first()
        .map(|i| i.name().to_string())
        .ok_or_else(|| "OCR 模型缺少输入节点".to_string())?;
    let output_name = session
        .outputs()
        .first()
        .map(|o| o.name().to_string())
        .ok_or_else(|| "OCR 模型缺少输出节点".to_string())?;
    Ok((session, input_name, output_name))
}

fn load_engine(pack: &ResolvedPack, data_dir: &Path) -> Result<LoadedOcr, String> {
    let env = ort_runtime::ensure_environment_for_pack(&pack.dir, data_dir)?;
    let threads = ort_runtime::default_intra_threads();

    let (det_session, det_input_name, det_output_name) =
        build_session(env, &pack.dir.join(DET_MODEL_FILE), threads)?;
    let (rec_session, rec_input_name, rec_output_name) =
        build_session(env, &pack.dir.join(REC_MODEL_FILE), threads)?;
    let dict = load_dictionary(&pack.dir.join(DICT_FILE))?;
    let config = ocr_pack::parse_config(&pack.manifest);

    Ok(LoadedOcr {
        version: pack.manifest.version.clone(),
        dir: pack.dir.clone(),
        det_session,
        det_input_name,
        det_output_name,
        rec_session,
        rec_input_name,
        rec_output_name,
        dict,
        config,
    })
}

/// Pads an image on all four sides by replicating edge pixels so text touching screenshot borders
/// still gets full DBNet convolutional context.
fn pad_replicate_border(img: &RgbaImage, pad: u32) -> RgbaImage {
    let w = img.width();
    let h = img.height();
    let out_w = w + pad * 2;
    let out_h = h + pad * 2;
    let mut out = RgbaImage::new(out_w, out_h);
    for y in 0..out_h {
        let sy = y.saturating_sub(pad).min(h - 1);
        for x in 0..out_w {
            let sx = x.saturating_sub(pad).min(w - 1);
            let p: &Rgba<u8> = img.get_pixel(sx, sy);
            out.put_pixel(x, y, *p);
        }
    }
    out
}

fn round_multiple_32(val: f32) -> u32 {
    let blocks = (val / 32.0).round().max(1.0) as u32;
    blocks * 32
}

fn extract_db_boxes(
    prob_map: &[f32],
    map_size: (usize, usize),
    padded_size: (u32, u32),
    orig_size: (u32, u32),
    cfg: &OcrPackConfig,
) -> Vec<PixelBox> {
    let (map_w, map_h) = map_size;
    let (padded_w, padded_h) = padded_size;
    let (orig_w, orig_h) = orig_size;
    if map_w == 0 || map_h == 0 || prob_map.len() < map_w * map_h {
        return Vec::new();
    }
    let total = map_w * map_h;
    let mut visited = vec![0u8; total];
    let mut queue: VecDeque<usize> = VecDeque::with_capacity(256);
    let mut raw_boxes: Vec<PixelBox> = Vec::new();

    let scale_x = padded_w as f32 / map_w as f32;
    let scale_y = padded_h as f32 / map_h as f32;

    for start in 0..total {
        if visited[start] != 0 || prob_map[start] < cfg.det_thresh {
            continue;
        }
        visited[start] = 1;
        queue.push_back(start);

        let mut min_x = start % map_w;
        let mut max_x = min_x;
        let mut min_y = start / map_w;
        let mut max_y = min_y;
        let mut count = 0usize;

        while let Some(idx) = queue.pop_front() {
            let x = idx % map_w;
            let y = idx / map_w;
            min_x = min_x.min(x);
            max_x = max_x.max(x);
            min_y = min_y.min(y);
            max_y = max_y.max(y);
            count += 1;

            if x > 0 {
                let n = idx - 1;
                if visited[n] == 0 && prob_map[n] >= cfg.det_thresh {
                    visited[n] = 1;
                    queue.push_back(n);
                }
            }
            if x + 1 < map_w {
                let n = idx + 1;
                if visited[n] == 0 && prob_map[n] >= cfg.det_thresh {
                    visited[n] = 1;
                    queue.push_back(n);
                }
            }
            if y > 0 {
                let n = idx - map_w;
                if visited[n] == 0 && prob_map[n] >= cfg.det_thresh {
                    visited[n] = 1;
                    queue.push_back(n);
                }
            }
            if y + 1 < map_h {
                let n = idx + map_w;
                if visited[n] == 0 && prob_map[n] >= cfg.det_thresh {
                    visited[n] = 1;
                    queue.push_back(n);
                }
            }
        }

        let bw = max_x - min_x + 1;
        let bh = max_y - min_y + 1;
        if bw < 3 || bh < 3 || count < 6 {
            continue;
        }

        // Mean probability over the component bounding box (mirrors PaddleOCR box_score_fast).
        let mut sum = 0.0f32;
        for y in min_y..=max_y {
            let row = &prob_map[y * map_w + min_x..=y * map_w + max_x];
            for &v in row {
                sum += v;
            }
        }
        let box_score = sum / (bw * bh) as f32;
        if box_score < cfg.box_thresh {
            continue;
        }

        // Analytical DBNet unclip expansion for axis-aligned text lines:
        // distance = area * unclip_ratio / perimeter.
        let area = (bw * bh) as f32;
        let perim = 2.0 * (bw + bh) as f32;
        let dist = (area * cfg.unclip_ratio / perim).max(1.0);
        let pad_x = dist * 1.15;
        let pad_y = dist * 0.95;

        let ex0 = ((min_x as f32 - pad_x) * scale_x - BORDER_PAD as f32)
            .floor()
            .clamp(0.0, orig_w as f32) as u32;
        let ey0 = ((min_y as f32 - pad_y) * scale_y - BORDER_PAD as f32)
            .floor()
            .clamp(0.0, orig_h as f32) as u32;
        let ex1 = (((max_x + 1) as f32 + pad_x) * scale_x - BORDER_PAD as f32)
            .ceil()
            .clamp(0.0, orig_w as f32) as u32;
        let ey1 = (((max_y + 1) as f32 + pad_y) * scale_y - BORDER_PAD as f32)
            .ceil()
            .clamp(0.0, orig_h as f32) as u32;

        if ex1.saturating_sub(ex0) >= 4 && ey1.saturating_sub(ey0) >= 4 {
            raw_boxes.push(PixelBox {
                x0: ex0,
                y0: ey0,
                x1: ex1,
                y1: ey1,
                score: box_score,
            });
        }
    }

    suppress_overlapping_boxes(raw_boxes)
}

fn suppress_overlapping_boxes(mut boxes: Vec<PixelBox>) -> Vec<PixelBox> {
    boxes.sort_by(|a, b| b.score.total_cmp(&a.score));
    let mut kept: Vec<PixelBox> = Vec::with_capacity(boxes.len());
    for cand in boxes {
        let cand_area = (cand.x1 - cand.x0) as f32 * (cand.y1 - cand.y0) as f32;
        let duplicate = kept.iter().any(|other| {
            let ix0 = cand.x0.max(other.x0);
            let iy0 = cand.y0.max(other.y0);
            let ix1 = cand.x1.min(other.x1);
            let iy1 = cand.y1.min(other.y1);
            if ix1 <= ix0 || iy1 <= iy0 {
                return false;
            }
            let inter = (ix1 - ix0) as f32 * (iy1 - iy0) as f32;
            let other_area = (other.x1 - other.x0) as f32 * (other.y1 - other.y0) as f32;
            inter / cand_area.min(other_area).max(1.0) >= 0.85
        });
        if !duplicate {
            kept.push(cand);
        }
    }
    kept
}

#[derive(Clone, Copy)]
struct CtcToken {
    start: usize,
    end: usize,
    first_step: usize,
    end_step: usize,
}

fn ctc_greedy_decode(
    logits_or_probs: &[f32],
    steps: usize,
    classes: usize,
    dict: &[String],
) -> (String, f32, Vec<CtcToken>) {
    if steps == 0 || classes == 0 || logits_or_probs.len() < steps * classes {
        return (String::new(), 0.0, Vec::new());
    }
    let mut text = String::new();
    let mut tokens: Vec<CtcToken> = Vec::new();
    let mut prev_idx = 0usize;
    let mut score_sum = 0.0f32;

    for t in 0..steps {
        let row = &logits_or_probs[t * classes..(t + 1) * classes];
        let mut best_idx = 0usize;
        let mut best_val = f32::NEG_INFINITY;
        for (idx, &v) in row.iter().enumerate() {
            if v > best_val {
                best_val = v;
                best_idx = idx;
            }
        }
        if let Some(ch) = dict
            .get(best_idx)
            .filter(|ch| best_idx != 0 && !ch.is_empty())
        {
            if best_idx == prev_idx {
                if let Some(token) = tokens.last_mut() {
                    token.end_step = t + 1;
                }
            } else {
                let prob = if (0.0..=1.001).contains(&best_val) {
                    best_val
                } else {
                    let sum_exp: f32 = row.iter().map(|v| (v - best_val).exp()).sum();
                    if sum_exp > 0.0 {
                        1.0 / sum_exp
                    } else {
                        0.0
                    }
                };
                let start = text.len();
                text.push_str(ch);
                tokens.push(CtcToken {
                    start,
                    end: text.len(),
                    first_step: t,
                    end_step: t + 1,
                });
                score_sum += prob;
            }
        }
        prev_idx = best_idx;
    }

    let mean_score = score_sum / tokens.len().max(1) as f32;
    (text, mean_score, tokens)
}

/// Finds whitespace between neighboring CTC centers in flat-background text, such as chat bubbles.
fn glyph_gap(image: &RgbaImage, b: PixelBox, from: f64, to: f64) -> (f64, f64) {
    let middle = (from + to) * 0.5;
    let radius = f64::from(b.y1 - b.y0) * 0.22;
    let left = from.max(middle - radius).ceil() as u32;
    let right = to.min(middle + radius).floor() as u32;
    let contrast =
        |a: &Rgba<u8>, b: &Rgba<u8>| (0..3).map(|i| a[i].abs_diff(b[i])).max().unwrap_or(0);
    let is_clear = |x| {
        let top = image.get_pixel(x, b.y0);
        let bottom = image.get_pixel(x, b.y1 - 1);
        contrast(top, bottom) <= 24
            && (b.y0 + 1..b.y1 - 1).all(|y| contrast(top, image.get_pixel(x, y)) <= 28)
    };
    let Some(nearest) = (left..right).filter(|&x| is_clear(x)).min_by(|&a, &b| {
        (f64::from(a) - middle)
            .abs()
            .total_cmp(&(f64::from(b) - middle).abs())
    }) else {
        return (middle, middle);
    };
    let mut start = nearest;
    let mut end = nearest + 1;
    while start > left && is_clear(start - 1) {
        start -= 1;
    }
    while end < right && is_clear(end) {
        end += 1;
    }
    (f64::from(start), f64::from(end))
}

fn locate_tokens(
    image: &RgbaImage,
    b: PixelBox,
    text: &str,
    tokens: &[CtcToken],
    source_px_per_step: f64,
) -> Vec<OcrSpan> {
    let image_width = f64::from(image.width());
    let image_height = f64::from(image.height());
    let line_right = f64::from(b.x1);
    let mut glyphs = tokens
        .iter()
        .filter_map(|token| {
            if text[token.start..token.end].trim().is_empty() {
                return None;
            }
            // Each timestep represents part of the padded batch tensor, not the unpadded crop width.
            let center = f64::from(b.x0)
                + (token.first_step + token.end_step) as f64 * 0.5 * source_px_per_step;
            (center < line_right).then_some((token, center))
        })
        .peekable();
    let mut left = f64::from(b.x0);
    let mut spans = Vec::new();
    while let Some((token, center)) = glyphs.next() {
        let (right, next_left) = glyphs
            .peek()
            .map_or((line_right, line_right), |&(_, next)| {
                glyph_gap(image, b, center, next)
            });
        spans.push(OcrSpan {
            start: token.start,
            end: token.end,
            x: left / image_width,
            y: f64::from(b.y0) / image_height,
            width: (right - left) / image_width,
            height: f64::from(b.y1 - b.y0) / image_height,
        });
        left = next_left;
    }
    spans
}

impl LoadedOcr {
    fn detect_boxes(&mut self, img: &RgbaImage, detailed: bool) -> Result<Vec<PixelBox>, String> {
        let orig_w = img.width();
        let orig_h = img.height();
        if orig_w == 0 || orig_h == 0 {
            return Ok(Vec::new());
        }

        let padded = pad_replicate_border(img, BORDER_PAD);
        let padded_w = padded.width();
        let padded_h = padded.height();

        let limit = if detailed {
            DET_LIMIT_DETAILED
        } else {
            DET_LIMIT_STANDARD
        };
        let max_side = padded_w.max(padded_h);
        let ratio = if max_side > limit {
            limit as f32 / max_side as f32
        } else if detailed && max_side < 800 {
            (limit as f32 / max_side as f32).min(2.0)
        } else {
            1.0
        };
        let resize_w = round_multiple_32(padded_w as f32 * ratio);
        let resize_h = round_multiple_32(padded_h as f32 * ratio);
        let resized = if resize_w == padded_w && resize_h == padded_h {
            padded
        } else {
            imageops::resize(&padded, resize_w, resize_h, imageops::FilterType::Triangle)
        };

        let rw = resize_w as usize;
        let rh = resize_h as usize;
        let plane = rw * rh;
        let mut input = vec![0.0f32; 3 * plane];
        let (ch0, rest) = input.split_at_mut(plane);
        let (ch1, ch2) = rest.split_at_mut(plane);

        // PaddleOCR DBNet expects BGR order with ImageNet mean/std.
        for y in 0..rh {
            let row_off = y * rw;
            for x in 0..rw {
                let p = resized.get_pixel(x as u32, y as u32);
                let i = row_off + x;
                ch0[i] = (p[2] as f32 / 255.0 - DET_MEAN[0]) / DET_STD[0];
                ch1[i] = (p[1] as f32 / 255.0 - DET_MEAN[1]) / DET_STD[1];
                ch2[i] = (p[0] as f32 / 255.0 - DET_MEAN[2]) / DET_STD[2];
            }
        }

        let tensor = Tensor::<f32>::from_array(([1usize, 3, rh, rw], input))
            .map_err(|e| format!("创建 OCR 检测输入张量失败: {e}"))?;
        let mut outputs = self
            .det_session
            .run(ort::inputs![self.det_input_name.as_str() => tensor])
            .map_err(|e| format!("运行 OCR 检测模型失败: {e}"))?;
        let out_val = outputs
            .remove(self.det_output_name.as_str())
            .ok_or_else(|| "OCR 检测模型没有输出张量".to_string())?;
        let (shape, data) = out_val
            .try_extract_tensor::<f32>()
            .map_err(|e| format!("读取 OCR 检测输出失败: {e}"))?;
        if shape.len() < 4 {
            return Err(format!("OCR 检测输出维度异常: {shape:?}"));
        }
        let out_h = shape[2].max(0) as usize;
        let out_w = shape[3].max(0) as usize;

        Ok(extract_db_boxes(
            data,
            (out_w, out_h),
            (padded_w, padded_h),
            (orig_w, orig_h),
            &self.config,
        ))
    }

    fn recognize_boxes(
        &mut self,
        img: &RgbaImage,
        boxes: &[PixelBox],
    ) -> Result<Vec<OnnxOcrLine>, String> {
        if boxes.is_empty() {
            return Ok(Vec::new());
        }
        let orig_w = img.width().max(1) as f64;
        let orig_h = img.height().max(1) as f64;

        // Sort indices by aspect ratio so every mini-batch has minimal right-padding waste.
        let mut order: Vec<(usize, u32)> = boxes
            .iter()
            .enumerate()
            .map(|(i, b)| {
                let bw = (b.x1 - b.x0).max(1) as f32;
                let bh = (b.y1 - b.y0).max(1) as f32;
                let rw = ((bw / bh) * REC_IMG_H as f32)
                    .ceil()
                    .clamp(8.0, REC_MAX_W as f32) as u32;
                (i, rw)
            })
            .collect();
        order.sort_by_key(|&(_, rw)| rw);

        let mut results: Vec<OnnxOcrLine> = Vec::with_capacity(boxes.len());

        for chunk in order.chunks(REC_BATCH_SIZE) {
            let batch_n = chunk.len();
            let raw_max_w = chunk.iter().map(|&(_, rw)| rw).max().unwrap_or(REC_IMG_H);
            let batch_w = (raw_max_w.div_ceil(8) * 8).max(REC_IMG_H) as usize;
            let rh = REC_IMG_H as usize;
            let plane = rh * batch_w;
            let sample_stride = 3 * plane;
            let mut input = vec![0.0f32; batch_n * sample_stride];

            for (bi, &(box_idx, target_w)) in chunk.iter().enumerate() {
                let b = boxes[box_idx];
                let crop = imageops::crop_imm(img, b.x0, b.y0, b.x1 - b.x0, b.y1 - b.y0).to_image();
                let resized =
                    imageops::resize(&crop, target_w, REC_IMG_H, imageops::FilterType::Triangle);

                let base = bi * sample_stride;
                let (ch0, rest) = input[base..base + sample_stride].split_at_mut(plane);
                let (ch1, ch2) = rest.split_at_mut(plane);
                let tw = target_w as usize;

                // PP-OCR recognition expects BGR normalized to [-1, 1] via (v/255 - 0.5) / 0.5.
                for y in 0..rh {
                    let row_off = y * batch_w;
                    for x in 0..tw {
                        let p = resized.get_pixel(x as u32, y as u32);
                        let i = row_off + x;
                        ch0[i] = (p[2] as f32 / 255.0 - 0.5) / 0.5;
                        ch1[i] = (p[1] as f32 / 255.0 - 0.5) / 0.5;
                        ch2[i] = (p[0] as f32 / 255.0 - 0.5) / 0.5;
                    }
                }
            }

            let tensor = Tensor::<f32>::from_array(([batch_n, 3, rh, batch_w], input))
                .map_err(|e| format!("创建 OCR 识别输入张量失败: {e}"))?;
            let mut outputs = self
                .rec_session
                .run(ort::inputs![self.rec_input_name.as_str() => tensor])
                .map_err(|e| format!("运行 OCR 识别模型失败: {e}"))?;
            let out_val = outputs
                .remove(self.rec_output_name.as_str())
                .ok_or_else(|| "OCR 识别模型没有输出张量".to_string())?;
            let (shape, data) = out_val
                .try_extract_tensor::<f32>()
                .map_err(|e| format!("读取 OCR 识别输出失败: {e}"))?;
            if shape.len() < 3 {
                return Err(format!("OCR 识别输出维度异常: {shape:?}"));
            }
            let steps = shape[1].max(0) as usize;
            let classes = shape[2].max(0) as usize;
            let per_item = steps * classes;

            for (bi, &(box_idx, target_w)) in chunk.iter().enumerate() {
                if (bi + 1) * per_item > data.len() {
                    break;
                }
                let slice = &data[bi * per_item..(bi + 1) * per_item];
                let (text, score, tokens) = ctc_greedy_decode(slice, steps, classes, &self.dict);
                if text.trim().is_empty() || score < self.config.rec_score_thresh {
                    continue;
                }
                let b = boxes[box_idx];
                let source_px_per_step =
                    f64::from(b.x1 - b.x0) * batch_w as f64 / (steps as f64 * f64::from(target_w));
                results.push(OnnxOcrLine {
                    spans: locate_tokens(img, b, &text, &tokens, source_px_per_step),
                    text,
                    x: f64::from(b.x0) / orig_w,
                    y: f64::from(b.y0) / orig_h,
                    width: f64::from(b.x1 - b.x0) / orig_w,
                    height: f64::from(b.y1 - b.y0) / orig_h,
                });
            }
        }

        Ok(results)
    }
}

/// Runs the selected PP-OCR pack on an RGBA image.
pub(crate) fn recognize_rgba(
    img: &RgbaImage,
    detailed: bool,
    pack: &ResolvedPack,
    data_dir: &Path,
) -> Result<Vec<OnnxOcrLine>, String> {
    let Ok(mut guard) = engine_lock().lock() else {
        return Err("OCR 引擎锁异常".to_string());
    };
    let needs_reload = match guard.loaded.as_ref() {
        Some(engine) => engine.version != pack.manifest.version || engine.dir != pack.dir,
        None => true,
    };
    if needs_reload {
        guard.loaded = None;
        #[cfg(debug_assertions)]
        let start = Instant::now();
        let engine = load_engine(pack, data_dir);
        #[cfg(debug_assertions)]
        eprintln!(
            "[ocr-ppocr] model_load_ms={:.2}",
            start.elapsed().as_secs_f64() * 1000.0
        );
        guard.loaded = Some(engine?);
    }
    let lines = match guard.loaded.as_mut() {
        Some(engine) => {
            let boxes = engine.detect_boxes(img, detailed)?;
            engine.recognize_boxes(img, &boxes)?
        }
        None => return Err("OCR 引擎未加载".to_string()),
    };
    guard.last_used = Instant::now();
    ensure_idle_reaper(&mut guard);
    Ok(lines)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ctc_decode_collapses_repeats_and_skips_blanks() {
        let dict = vec![
            "".to_string(),
            "你".to_string(),
            "好".to_string(),
            " ".to_string(),
        ];
        // Sequence: [blank, 你, 你, blank, 好, 空格, 好] -> "你好 好"
        let seq = [0usize, 1, 1, 0, 2, 3, 2];
        let mut probs = vec![0.01f32; seq.len() * dict.len()];
        for (t, &cls) in seq.iter().enumerate() {
            probs[t * dict.len() + cls] = 0.95;
        }
        let (text, score, tokens) = ctc_greedy_decode(&probs, seq.len(), dict.len(), &dict);
        assert_eq!(text, "你好 好");
        assert!(score > 0.9);
        assert_eq!((tokens[0].start, tokens[0].end), (0, "你".len()));
        assert_eq!((tokens[0].first_step, tokens[0].end_step), (1, 3));
    }

    #[test]
    fn token_positions_exclude_batch_padding_and_follow_the_gap_between_glyphs() {
        let mut image = RgbaImage::from_pixel(100, 20, Rgba([255, 255, 255, 255]));
        for y in 4..16 {
            for x in (12..37).chain(44..68) {
                image.put_pixel(x, y, Rgba([0, 0, 0, 255]));
            }
        }
        let line = PixelBox {
            x0: 10,
            y0: 2,
            x1: 70,
            y1: 18,
            score: 1.0,
        };
        let tokens = [
            CtcToken {
                start: 0,
                end: 1,
                first_step: 6,
                end_step: 8,
            },
            CtcToken {
                start: 1,
                end: 4,
                first_step: 22,
                end_step: 24,
            },
            CtcToken {
                start: 4,
                end: 5,
                first_step: 36,
                end_step: 38,
            },
        ];
        let spans = locate_tokens(&image, line, "@林X", &tokens, 2.0);
        assert_eq!(spans.len(), 2);
        assert!((spans[0].x + spans[0].width - 0.37).abs() < 1e-9);
        assert!((spans[1].x - 0.43).abs() < 1e-9);
        assert_eq!((spans[1].start, spans[1].end), (1, 4));
    }

    #[test]
    fn db_box_extraction_finds_and_unclips_text_line() {
        let w = 64usize;
        let h = 32usize;
        let mut map = vec![0.0f32; w * h];
        // Place a high-probability text kernel at x=16..48, y=12..18 (inside 16px border).
        for y in 12..18 {
            for x in 16..48 {
                map[y * w + x] = 0.92;
            }
        }
        let cfg = OcrPackConfig {
            det_thresh: 0.3,
            box_thresh: 0.55,
            unclip_ratio: 1.5,
            rec_score_thresh: 0.5,
        };
        let boxes = extract_db_boxes(&map, (w, h), (128, 64), (96, 32), &cfg);
        assert_eq!(boxes.len(), 1);
        let b = boxes[0];
        assert!(b.x1 > b.x0 + 20);
        assert!(b.y1 > b.y0 + 8);
    }

    #[test]
    fn ocr_pack_recognizes_real_screenshot_text() {
        let Ok(packs_root) = std::env::var("PINCLIP_OCR_TEST_PACKS_DIR") else {
            return;
        };
        let Ok(png_path) = std::env::var("PINCLIP_OCR_TEST_PNG") else {
            return;
        };
        let bytes = std::fs::read(&png_path).expect("read test png");
        let img = image::load_from_memory(&bytes).expect("decode png").to_rgba8();
        let temp_data = std::env::temp_dir().join("pinclip_ocr_test_data");
        let t0 = Instant::now();
        let pack = crate::ocr_pack::resolve_pack(&temp_data, Some(Path::new(&packs_root)))
            .expect("OCR pack");
        let lines = recognize_rgba(&img, false, &pack, &temp_data).expect("OCR succeeds");
        let elapsed = t0.elapsed();
        println!("PP-OCRv5 recognized {} lines in {:?}", lines.len(), elapsed);
        for line in &lines {
            println!(
                "  [{:.3},{:.3} {:.3}x{:.3}] {}",
                line.x, line.y, line.width, line.height, line.text
            );
        }
        assert!(!lines.is_empty(), "expected non-empty OCR lines");
    }
}
