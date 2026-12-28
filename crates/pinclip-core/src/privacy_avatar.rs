use std::collections::{HashMap, VecDeque};

use image::RgbImage;

use crate::privacy_scan::PrivacyImage;
use crate::privacy::{mention_ranges, region_for_bytes, PrivacyKind, PrivacyRegion};
use crate::translate::ocr::OcrBlock;

const MAX_ANALYSIS_DIM: u32 = 640;
const TILE_SIZE: usize = 48;
const FLAT_GRADIENT_MAX: i32 = 10;
const FG_COLOR_DIST_THRESHOLD: i32 = 34;

/// Results from the fast visual chat/list detector: avatar boxes and avatar-anchored sender/contact names.
#[derive(Debug, Default)]
pub struct VisualChatDetections {
    pub avatars: Vec<PrivacyRegion>,
    pub chat_names: Vec<PrivacyRegion>,
    pub(crate) sender_names: Vec<String>,
}

#[cfg(target_os = "macos")]
mod macos_vision_faces {
    use std::ffi::{c_char, CStr};

    use serde::Deserialize;

    use crate::privacy::{PrivacyKind, PrivacyRegion};
    use crate::privacy_scan::PrivacyImage;

    extern "C" {
        fn pinclip_core_vision_faces_bgra(
            data: *const u8,
            len: usize,
            width: usize,
            height: usize,
            out_error: *mut *mut c_char,
        ) -> *mut c_char;
        fn pinclip_core_free_cstr(ptr: *mut c_char);
    }

    #[derive(Deserialize)]
    struct FaceBox {
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    }

    pub fn detect_faces(image: PrivacyImage<'_>) -> Result<Vec<PrivacyRegion>, String> {
        let mut err_ptr = std::ptr::null_mut();
        let json_ptr = unsafe {
            pinclip_core_vision_faces_bgra(
                image.bytes().as_ptr(),
                image.bytes().len(),
                image.width() as usize,
                image.height() as usize,
                &mut err_ptr,
            )
        };
        let error = if err_ptr.is_null() { None } else { Some(take_string(err_ptr)) };
        if json_ptr.is_null() {
            return Err(error.unwrap_or_else(|| "Apple Vision face detection failed".into()));
        }
        let boxes: Vec<FaceBox> = serde_json::from_str(&take_string(json_ptr))
            .map_err(|err| format!("Invalid Vision face result: {err}"))?;
        Ok(boxes
            .into_iter()
            .filter_map(|b| {
                let x = b.x.clamp(0.0, 1.0);
                let y = b.y.clamp(0.0, 1.0);
                let w = b.width.clamp(0.0, 1.0 - x);
                let h = b.height.clamp(0.0, 1.0 - y);
                if w >= 0.01 && h >= 0.01 {
                    Some(PrivacyRegion {
                        x,
                        y,
                        width: w,
                        height: h,
                        kind: PrivacyKind::Avatar,
                    })
                } else {
                    None
                }
            })
            .collect())
    }

    fn take_string(ptr: *mut c_char) -> String {
        unsafe {
            let value = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            pinclip_core_free_cstr(ptr);
            value
        }
    }
}

pub(crate) fn detect_os_face_regions(
    image: PrivacyImage<'_>,
) -> Result<Option<Vec<PrivacyRegion>>, String> {
    #[cfg(target_os = "macos")]
    {
        macos_vision_faces::detect_faces(image).map(Some)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = image;
        Ok(None)
    }
}

pub(crate) struct PreparedChat {
    image: RgbImage,
    backgrounds: TileBackgrounds,
    candidates: Vec<CandidateBlob>,
}

pub(crate) fn prepare_visual_chat(image: PrivacyImage<'_>) -> PreparedChat {
    prepare_chat_rgb(sample_rgb(image, RectPx {
        x: 0,
        y: 0,
        w: image.width() as usize,
        h: image.height() as usize,
    }))
}

pub(crate) fn detect_visual_chat_elements(
    image: PrivacyImage<'_>,
    prepared: PreparedChat,
    blocks: &[OcrBlock],
) -> VisualChatDetections {
    let mut result = finish_chat(prepared, blocks);
    if image.width().max(image.height()) <= 1280 || blocks.is_empty() {
        return result;
    }

    for bounds in detail_crops(image, blocks, &result.avatars) {
        let crop_blocks = crop_ocr_blocks(image, bounds, blocks);
        let detail = finish_chat(prepare_chat_rgb(sample_rgb(image, bounds)), &crop_blocks);
        let normalize = |mut region: PrivacyRegion| {
            let width = f64::from(image.width());
            let height = f64::from(image.height());
            region.x = (bounds.x as f64 + region.x * bounds.w as f64) / width;
            region.y = (bounds.y as f64 + region.y * bounds.h as f64) / height;
            region.width *= bounds.w as f64 / width;
            region.height *= bounds.h as f64 / height;
            region
        };
        result.avatars.extend(detail.avatars.into_iter().map(normalize));
        result.chat_names.extend(detail.chat_names.into_iter().map(normalize));
        result.sender_names.extend(detail.sender_names);
    }
    result
}

fn crop_ocr_blocks(image: PrivacyImage<'_>, bounds: RectPx, blocks: &[OcrBlock]) -> Vec<OcrBlock> {
    let width = f64::from(image.width());
    let height = f64::from(image.height());
    let crop_width = bounds.w as f64;
    let crop_height = bounds.h as f64;
    blocks.iter().filter_map(|block| {
        let left = block.x * width - bounds.x as f64;
        let top = block.y * height - bounds.y as f64;
        let line_width = block.width * width;
        let line_height = block.height * height;
        if left >= crop_width || top >= crop_height || left + line_width <= 0.0 || top + line_height <= 0.0 {
            return None;
        }
        // Partial lines still describe where text appears. Keep their extents so that they
        // cannot later be used as complete sender-name lines.
        let mut local = block.clone();
        local.x = left / crop_width;
        local.y = top / crop_height;
        local.width = line_width / crop_width;
        local.height = line_height / crop_height;
        for span in &mut local.spans {
            span.x = (span.x * width - bounds.x as f64) / crop_width;
            span.y = (span.y * height - bounds.y as f64) / crop_height;
            span.width *= width / crop_width;
            span.height *= height / crop_height;
        }
        Some(local)
    }).collect()
}

fn detail_crops(image: PrivacyImage<'_>, blocks: &[OcrBlock], detected: &[PrivacyRegion]) -> Vec<RectPx> {
    const EDGE: usize = 384;
    const STEP: usize = EDGE / 2;
    const MAX_CROPS: usize = 10;
    let width = image.width() as usize;
    let height = image.height() as usize;
    let mut scores = HashMap::<RectPx, usize>::new();
    for block in blocks {
        let line_height = (block.height * height as f64).round() as usize;
        if !(6..=96).contains(&line_height) {
            continue;
        }
        let center_y = block.y + block.height * 0.5;
        let center_xs = [block.x, block.x + block.width];
        for edge in center_xs {
            let search_radius = (line_height * 4).clamp(32, EDGE / 3);
            let covered = detected.iter().any(|region| {
                let near_x = ((region.x + region.width * 0.5 - edge) * width as f64).abs();
                let near_y = ((region.y + region.height * 0.5 - center_y) * height as f64).abs();
                near_x <= search_radius as f64 && near_y <= line_height as f64 * 2.0
            });
            if covered {
                continue;
            }
            let anchor_x = (edge * width as f64) as usize;
            let anchor_y = (center_y * height as f64) as usize;
            let grid_start = |anchor: usize, size: usize| {
                ((anchor + STEP / 2) / STEP * STEP)
                    .saturating_sub(EDGE / 2)
                    .min(size.saturating_sub(EDGE))
            };
            let bounds = RectPx {
                x: grid_start(anchor_x, width),
                y: grid_start(anchor_y, height),
                w: width.min(EDGE),
                h: height.min(EDGE),
            };
            *scores.entry(bounds).or_default() += 1;
        }
    }
    let mut ranked: Vec<_> = scores.into_iter().collect();
    ranked.sort_unstable_by_key(|(rect, score)| (std::cmp::Reverse(*score), rect.y, rect.x));
    ranked.into_iter().take(MAX_CROPS).map(|(rect, _)| rect).collect()
}

fn sample_rgb(image: PrivacyImage<'_>, bounds: RectPx) -> RgbImage {
    let limit = MAX_ANALYSIS_DIM as usize;
    let scale = bounds.w.max(bounds.h).max(limit);
    let width = (bounds.w * limit / scale).max(1);
    let height = (bounds.h * limit / scale).max(1);
    let stride = image.width() as usize * 4;
    let pixels = image.bytes();
    let mut rgb = Vec::with_capacity(width * height * 3);
    for y in 0..height {
        let row = (bounds.y + y * bounds.h / height) * stride;
        for x in 0..width {
            let offset = row + (bounds.x + x * bounds.w / width) * 4;
            rgb.extend_from_slice(&[pixels[offset + 2], pixels[offset + 1], pixels[offset]]);
        }
    }
    RgbImage::from_raw(width as u32, height as u32, rgb).expect("sampled RGB image dimensions")
}

#[derive(Debug, Clone)]
struct CandidateBlob {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    has_adjacent_text: bool,
    is_rich_photo: bool,
    is_colored_initial: bool,
}

impl CandidateBlob {
    fn cx(&self) -> f32 {
        self.x as f32 + self.w as f32 * 0.5
    }

    fn cy(&self) -> f32 {
        self.y as f32 + self.h as f32 * 0.5
    }

    fn min_side(&self) -> usize {
        self.w.min(self.h)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct RectPx {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
}

#[derive(Debug, Clone, Copy)]
struct PixelOcrBox {
    block_idx: usize,
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
    char_count: usize,
    clipped: bool,
}

#[cfg(test)]
fn detect_visual_chat_elements_in_rgb(
    img: &RgbImage,
    ocr_blocks: &[OcrBlock],
) -> VisualChatDetections {
    finish_chat(prepare_chat_rgb(img.clone()), ocr_blocks)
}

fn prepare_chat_rgb(image: RgbImage) -> PreparedChat {
    let aw = image.width() as usize;
    let ah = image.height() as usize;
    let raw = image.as_raw();
    let backgrounds = estimate_tile_backgrounds(raw, aw, ah);
    let candidates = if aw >= 32 && ah >= 32 {
        let foreground = morph_close_1px(&build_foreground_mask(raw, aw, ah, &backgrounds), aw, ah);
        extract_candidates(raw, &foreground, &backgrounds, aw, ah)
    } else {
        Vec::new()
    };
    PreparedChat { image, backgrounds, candidates }
}

fn finish_chat(prepared: PreparedChat, ocr_blocks: &[OcrBlock]) -> VisualChatDetections {
    let PreparedChat { image, backgrounds: tile_bgs, candidates } = prepared;
    if candidates.is_empty() {
        return VisualChatDetections::default();
    }
    let aw = image.width() as usize;
    let ah = image.height() as usize;
    let raw = image.as_raw();
    let ocr_px: Vec<PixelOcrBox> = ocr_blocks
        .iter()
        .enumerate()
        .filter_map(|(block_idx, b)| {
            let trimmed = b.text.trim();
            if trimmed.is_empty() || b.width <= 0.0 || b.height <= 0.0 {
                return None;
            }
            let left = (b.x.clamp(0.0, 1.0) as f32) * aw as f32;
            let top = (b.y.clamp(0.0, 1.0) as f32) * ah as f32;
            let right = ((b.x + b.width).clamp(0.0, 1.0) as f32) * aw as f32;
            let bottom = ((b.y + b.height).clamp(0.0, 1.0) as f32) * ah as f32;
            Some(PixelOcrBox {
                block_idx,
                left,
                top,
                right,
                bottom,
                char_count: trimmed.chars().count(),
                clipped: b.x < 0.0 || b.y < 0.0 || b.x + b.width > 1.0 || b.y + b.height > 1.0,
            })
        })
        .collect();

    let candidates: Vec<_> = candidates.into_iter().filter_map(|mut candidate| {
        if is_glyph_in_text_line(&candidate, &ocr_px) {
            return None;
        }
        let (chars_inside, blocks_inside, adjacent) = analyze_ocr_context(
            candidate.x, candidate.y, candidate.w, candidate.h, &ocr_px,
        );
        if chars_inside >= 4 || blocks_inside >= 2 || (chars_inside > 0 && !candidate.is_colored_initial) {
            return None;
        }
        candidate.has_adjacent_text = adjacent;
        candidate.is_rich_photo &= chars_inside == 0;
        Some(candidate)
    }).collect();

    let mut avatars = Vec::new();
    let mut accepted_avatars: Vec<(&CandidateBlob, usize)> = Vec::new();

    for (idx, cand) in candidates.iter().enumerate() {
        let mut col_mates = 0usize;
        let mut row_mates = 0usize;

        for (j, other) in candidates.iter().enumerate() {
            if idx == j {
                continue;
            }
            let w_ratio = cand.w as f32 / other.w.max(1) as f32;
            let h_ratio = cand.h as f32 / other.h.max(1) as f32;
            if !(0.72..=1.38).contains(&w_ratio) || !(0.72..=1.38).contains(&h_ratio) {
                continue;
            }
            let dx = (cand.cx() - other.cx()).abs();
            let dy = (cand.cy() - other.cy()).abs();
            let max_w = cand.w.max(other.w) as f32;
            let max_h = cand.h.max(other.h) as f32;

            if dx <= max_w * 0.35 && dy >= max_h * 0.85 {
                col_mates += 1;
            }
            if dy <= max_h * 0.35 && dx >= max_w * 0.85 {
                row_mates += 1;
            }
        }

        // Guard against horizontal icon toolbars, app docks, and emoji pickers.
        if row_mates >= 3 && col_mates == 0 {
            continue;
        }
        // Guard against dense 2D icon grids (e.g. emoji/sticker pickers: 4+ across AND 3+ rows).
        if row_mates >= 3 && col_mates >= 2 && !cand.has_adjacent_text {
            continue;
        }

        let accept = if col_mates >= 1 {
            cand.has_adjacent_text || cand.is_rich_photo || cand.is_colored_initial
        } else {
            cand.has_adjacent_text
                && ((cand.is_rich_photo && cand.min_side() >= 20)
                    || (cand.is_colored_initial && cand.min_side() >= 20))
        };

        if accept {
            accepted_avatars.push((cand, col_mates));
            let pad = 1.0f32;
            let nx = ((cand.x as f32 - pad).max(0.0) / aw as f32) as f64;
            let ny = ((cand.y as f32 - pad).max(0.0) / ah as f32) as f64;
            let nr = (((cand.x + cand.w) as f32 + pad).min(aw as f32) / aw as f32) as f64;
            let nb = (((cand.y + cand.h) as f32 + pad).min(ah as f32) / ah as f32) as f64;
            if nr > nx && nb > ny {
                avatars.push(PrivacyRegion {
                    x: nx,
                    y: ny,
                    width: nr - nx,
                    height: nb - ny,
                    kind: PrivacyKind::Avatar,
                });
            }
        }
    }

    let (chat_names, sender_names) =
        detect_chat_names_near_avatars(raw, &tile_bgs, aw, ah, &accepted_avatars, &ocr_px, ocr_blocks)
            .into_iter()
            .unzip();

    VisualChatDetections {
        avatars,
        chat_names,
        sender_names,
    }
}

fn is_glyph_in_text_line(candidate: &CandidateBlob, ocr: &[PixelOcrBox]) -> bool {
    let left = candidate.x as f32;
    let top = candidate.y as f32;
    let width = candidate.w as f32;
    let height = candidate.h as f32;
    let right = left + width;
    let bottom = top + height;

    // Measure coverage of the candidate itself. A glyph can occupy only a few percent of a long OCR line.
    ocr.iter().any(|line| {
        if line.char_count < 2 || line.right - line.left < width * 1.75 || height > (line.bottom - line.top) * 1.25 {
            return false;
        }
        let overlap_w = (right.min(line.right) - left.max(line.left)).max(0.0);
        let overlap_h = (bottom.min(line.bottom) - top.max(line.top)).max(0.0);
        overlap_w * overlap_h >= width * height * 0.75
    })
}

/// Identifies chat sender / contact list nicknames anchored immediately to the right of
/// detected left-side avatars (above the message bubble or contact preview line).
/// Distinguishes sender names from 1-on-1 message bubbles using stacked-line & canvas-background cues.
fn detect_chat_names_near_avatars(
    raw: &[u8],
    bgs: &TileBackgrounds,
    aw: usize,
    ah: usize,
    avatars: &[(&CandidateBlob, usize)],
    ocr_px: &[PixelOcrBox],
    ocr_blocks: &[OcrBlock],
) -> Vec<(PrivacyRegion, String)> {
    let mut names = Vec::new();
    let mut used_blocks: Vec<usize> = Vec::new();

    for &(av, col_mates) in avatars {
        let av_right = (av.x + av.w) as f32;
        let av_top = av.y as f32;
        let av_bottom = (av.y + av.h) as f32;
        let av_w = av.w as f32;
        let av_h = av.h as f32;

        // Collect single-line OCR blocks immediately to the right of this avatar and aligned with its top half.
        let mut best: Option<(f32, &PixelOcrBox, usize, usize)> = None;
        for b in ocr_px {
            if b.clipped || used_blocks.contains(&b.block_idx) {
                continue;
            }
            let gap_right = b.left - av_right;
            if gap_right < -av_w * 0.15 || gap_right > av_w * 2.2 {
                continue;
            }
            let bh = b.bottom - b.top;
            if bh <= 0.0 || bh > av_h * 0.78 {
                continue;
            }
            let b_mid_y = (b.top + b.bottom) * 0.5;
            if b.top < av_top - av_h * 0.45 || b_mid_y > av_top + av_h * 0.62 {
                continue;
            }

            let block = &ocr_blocks[b.block_idx];
            if !mention_ranges(block, &[]).is_empty() {
                continue;
            }
            let Some((name_start, name_end)) = extract_chat_name_span(&block.text) else {
                continue;
            };

            // Verify this top-aligned line is a sender/contact name rather than a standalone 1-on-1 bubble:
            // (a) Stacked pair: another OCR line (message bubble or preview) sits directly below it, OR
            // (b) Column header: part of a multi-avatar column and text sits directly on the flat chat canvas.
            let has_line_below = ocr_px.iter().any(|other| {
                if other.block_idx == b.block_idx {
                    return false;
                }
                let below = other.top >= b.bottom - bh * 0.2 && other.top <= av_bottom + av_h * 1.6;
                if !below {
                    return false;
                }
                other.left >= av_right - av_w * 0.2
                    && other.left <= av_right + av_w * 3.8
                    && other.right > b.left
            });

            let on_flat_canvas = text_sits_on_flat_canvas(raw, bgs, aw, ah, *b);
            let is_top_header_zone = b_mid_y <= av_top + av_h * 0.46;

            let confirmed_name =
                has_line_below || (col_mates >= 1 && on_flat_canvas && is_top_header_zone);
            if !confirmed_name {
                continue;
            }

            // Prefer the block closest to the avatar's top-right edge.
            let score = gap_right.max(0.0) + (b.top - av_top).abs() * 1.5;
            if best.as_ref().map(|(s, _, _, _)| score < *s).unwrap_or(true) {
                best = Some((score, b, name_start, name_end));
            }
        }

        if let Some((_, b, name_start, name_end)) = best {
            used_blocks.push(b.block_idx);
            let block = &ocr_blocks[b.block_idx];
            names.push((
                region_for_bytes(block, &block.text, name_start, name_end, PrivacyKind::Person),
                block.text[name_start..name_end].to_owned(),
            ));
        }
    }

    names
}

fn text_sits_on_flat_canvas(
    raw: &[u8],
    bgs: &TileBackgrounds,
    aw: usize,
    ah: usize,
    b: PixelOcrBox,
) -> bool {
    let x0 = (b.left.floor().max(0.0) as usize).min(aw.saturating_sub(1));
    let x1 = (b.right.ceil().max(0.0) as usize).min(aw.saturating_sub(1));
    let y_top = b.top.floor().max(0.0) as usize;
    let y_bot = b.bottom.ceil().max(0.0) as usize;
    if x1 <= x0 {
        return false;
    }

    let mut matches = 0usize;
    let mut total = 0usize;
    let mut sample = |x: usize, y: usize| {
        total += 1;
        if color_dist(rgb_at(raw, aw, x, y), bgs.at(x, y)) <= 24 {
            matches += 1;
        }
    };

    if y_top >= 2 {
        for x in (x0..=x1).step_by(3) {
            sample(x, y_top - 2);
        }
    }
    if y_bot + 2 < ah {
        for x in (x0..=x1).step_by(3) {
            sample(x, y_bot + 2);
        }
    }

    total > 0 && matches * 100 >= total * 65
}

/// Extracts the byte span of a chat sender / contact nickname from an OCR line, stripping
/// trailing timestamps/dates (e.g. `"Alice 10:23"` → `"Alice"`) and rejecting timestamps,
/// status badges, or full sentences.
fn extract_chat_name_span(raw: &str) -> Option<(usize, usize)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lead_trim = raw.len() - raw.trim_start().len();

    // Strip trailing time / date / relative-time suffixes commonly OCR'd onto the same row as a username.
    let mut candidate = trimmed;
    loop {
        let next = strip_trailing_chat_time(candidate);
        if next.len() == candidate.len() {
            break;
        }
        candidate = next.trim_end();
    }

    let char_count = candidate.chars().count();
    if char_count == 0 || char_count > 26 {
        return None;
    }
    if is_non_name_ui_token(candidate) {
        return None;
    }
    // Reject full sentence-like lines (e.g. long message body with sentence punctuation).
    if char_count > 10
        && candidate.ends_with(['。', '！', '？', '?', '!'])
    {
        return None;
    }
    // Must contain at least one letter or CJK ideograph (not pure digits/symbols/punctuation).
    let has_alpha_or_cjk = candidate
        .chars()
        .any(|c| c.is_alphabetic() || (c as u32) >= 0x2E80);
    if !has_alpha_or_cjk {
        return None;
    }

    let start = lead_trim;
    let end = lead_trim + candidate.len();
    Some((start, end))
}

fn strip_trailing_chat_time(s: &str) -> &str {
    // Look for whitespace-separated trailing time/date token.
    let Some(split_pos) = s.rfind(char::is_whitespace) else {
        return s;
    };
    let tail = s[split_pos..].trim();
    if is_time_or_date_token(tail) {
        s[..split_pos].trim_end()
    } else {
        s
    }
}

fn is_time_or_date_token(s: &str) -> bool {
    let t = s.trim();
    if t.is_empty() {
        return false;
    }
    let lower = t.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "am" | "pm"
            | "yesterday"
            | "today"
            | "just"
            | "now"
            | "昨天"
            | "今天"
            | "前天"
            | "刚刚"
            | "上午"
            | "下午"
            | "晚上"
            | "凌晨"
            | "周一"
            | "周二"
            | "周三"
            | "周四"
            | "周五"
            | "周六"
            | "周日"
            | "星期一"
            | "星期二"
            | "星期三"
            | "星期四"
            | "星期五"
            | "星期六"
            | "星期日"
            | "星期天"
    ) {
        return true;
    }
    // HH:MM or HH:MM:SS
    let colon_parts: Vec<&str> = t.split([':', '：']).collect();
    if (colon_parts.len() == 2 || colon_parts.len() == 3)
        && colon_parts
            .iter()
            .all(|p| !p.is_empty() && p.len() <= 2 && p.bytes().all(|b| b.is_ascii_digit()))
    {
        return true;
    }
    // YYYY/MM/DD, MM/DD, YYYY-MM-DD, MM-DD, M月D日
    if t.ends_with('日') && t.contains('月') {
        let digits = t.chars().filter(|c| c.is_ascii_digit()).count();
        if (2..=8).contains(&digits) {
            return true;
        }
    }
    let slash_parts: Vec<&str> = t.split(['/', '-']).collect();
    (slash_parts.len() == 2 || slash_parts.len() == 3)
        && slash_parts
            .iter()
            .all(|p| !p.is_empty() && p.len() <= 4 && p.bytes().all(|b| b.is_ascii_digit()))
}

fn is_non_name_ui_token(s: &str) -> bool {
    if is_time_or_date_token(s) {
        return true;
    }
    let trimmed = s.trim();
    if (trimmed.starts_with('[') && trimmed.ends_with(']'))
        || (trimmed.starts_with('【') && trimmed.ends_with('】'))
    {
        return true;
    }
    matches!(
        trimmed,
        "已读" | "未读" | "置顶" | "免打扰" | "撤回了一条消息" | "回复" | "转发" | "编辑" | "删除"
    )
}

fn rgb_at(raw: &[u8], aw: usize, x: usize, y: usize) -> [i32; 3] {
    let idx = (y * aw + x) * 3;
    [
        i32::from(raw[idx]),
        i32::from(raw[idx + 1]),
        i32::from(raw[idx + 2]),
    ]
}

fn color_dist(a: [i32; 3], b: [i32; 3]) -> i32 {
    (a[0] - b[0]).abs() + (a[1] - b[1]).abs() + (a[2] - b[2]).abs()
}

fn quantize_color(c: [i32; 3]) -> u16 {
    let r = (c[0] >> 3) as u16;
    let g = (c[1] >> 3) as u16;
    let b = (c[2] >> 3) as u16;
    (r << 10) | (g << 5) | b
}

fn dequantize_color(key: u16) -> [i32; 3] {
    let r = i32::from((key >> 10) & 31) * 8 + 4;
    let g = i32::from((key >> 5) & 31) * 8 + 4;
    let b = i32::from(key & 31) * 8 + 4;
    [r, g, b]
}

fn is_flat_pixel(raw: &[u8], aw: usize, ah: usize, x: usize, y: usize) -> bool {
    let c = rgb_at(raw, aw, x, y);
    if x + 1 < aw && color_dist(c, rgb_at(raw, aw, x + 1, y)) > FLAT_GRADIENT_MAX {
        return false;
    }
    if y + 1 < ah && color_dist(c, rgb_at(raw, aw, x, y + 1)) > FLAT_GRADIENT_MAX {
        return false;
    }
    true
}

struct TileBackgrounds {
    cols: usize,
    rows: usize,
    colors: Vec<[i32; 3]>,
}

impl TileBackgrounds {
    fn at(&self, x: usize, y: usize) -> [i32; 3] {
        let tx = (x / TILE_SIZE).min(self.cols - 1);
        let ty = (y / TILE_SIZE).min(self.rows - 1);
        self.colors[ty * self.cols + tx]
    }
}

fn estimate_tile_backgrounds(raw: &[u8], aw: usize, ah: usize) -> TileBackgrounds {
    let cols = aw.div_ceil(TILE_SIZE).max(1);
    let rows = ah.div_ceil(TILE_SIZE).max(1);
    let mut global_hist: HashMap<u16, u32> = HashMap::new();
    let mut tile_candidates: Vec<Option<[i32; 3]>> = vec![None; cols * rows];

    for ty in 0..rows {
        let y0 = ty * TILE_SIZE;
        let y1 = ((ty + 1) * TILE_SIZE).min(ah);
        for tx in 0..cols {
            let x0 = tx * TILE_SIZE;
            let x1 = ((tx + 1) * TILE_SIZE).min(aw);
            let mut hist: HashMap<u16, u32> = HashMap::new();
            let mut sampled = 0u32;
            let mut flat_count = 0u32;

            let mut y = y0;
            while y < y1 {
                let mut x = x0;
                while x < x1 {
                    sampled += 1;
                    if is_flat_pixel(raw, aw, ah, x, y) {
                        flat_count += 1;
                        let key = quantize_color(rgb_at(raw, aw, x, y));
                        *hist.entry(key).or_insert(0) += 1;
                        *global_hist.entry(key).or_insert(0) += 1;
                    }
                    x += 2;
                }
                y += 2;
            }

            if flat_count * 5 >= sampled.max(1) {
                if let Some((&best_key, _)) = hist.iter().max_by_key(|(_, &cnt)| cnt) {
                    tile_candidates[ty * cols + tx] = Some(dequantize_color(best_key));
                }
            }
        }
    }

    let global_bg = global_hist
        .iter()
        .max_by_key(|(_, &cnt)| cnt)
        .map(|(&k, _)| dequantize_color(k))
        .unwrap_or([255, 255, 255]);

    let colors = tile_candidates
        .into_iter()
        .map(|c| c.unwrap_or(global_bg))
        .collect();

    TileBackgrounds { cols, rows, colors }
}

fn build_foreground_mask(raw: &[u8], aw: usize, ah: usize, bgs: &TileBackgrounds) -> Vec<u8> {
    let mut mask = vec![0u8; aw * ah];
    for y in 0..ah {
        for x in 0..aw {
            let c = rgb_at(raw, aw, x, y);
            let bg = bgs.at(x, y);
            if color_dist(c, bg) > FG_COLOR_DIST_THRESHOLD {
                mask[y * aw + x] = 1;
            }
        }
    }
    mask
}

fn morph_close_1px(mask: &[u8], aw: usize, ah: usize) -> Vec<u8> {
    let mut dilated = vec![0u8; aw * ah];
    for y in 0..ah {
        let y0 = y.saturating_sub(1);
        let y1 = (y + 1).min(ah - 1);
        for x in 0..aw {
            if mask[y * aw + x] != 0 {
                dilated[y * aw + x] = 1;
                continue;
            }
            let x0 = x.saturating_sub(1);
            let x1 = (x + 1).min(aw - 1);
            'outer: for ny in y0..=y1 {
                for nx in x0..=x1 {
                    if mask[ny * aw + nx] != 0 {
                        dilated[y * aw + x] = 1;
                        break 'outer;
                    }
                }
            }
        }
    }

    let mut closed = vec![0u8; aw * ah];
    for y in 0..ah {
        let y0 = y.saturating_sub(1);
        let y1 = (y + 1).min(ah - 1);
        for x in 0..aw {
            if dilated[y * aw + x] == 0 {
                continue;
            }
            let x0 = x.saturating_sub(1);
            let x1 = (x + 1).min(aw - 1);
            let mut all_on = true;
            'check: for ny in y0..=y1 {
                for nx in x0..=x1 {
                    if dilated[ny * aw + nx] == 0 {
                        all_on = false;
                        break 'check;
                    }
                }
            }
            if all_on {
                closed[y * aw + x] = 1;
            }
        }
    }
    closed
}

fn extract_candidates(
    raw: &[u8],
    fg: &[u8],
    bgs: &TileBackgrounds,
    aw: usize,
    ah: usize,
) -> Vec<CandidateBlob> {
    let mut visited = vec![0u8; aw * ah];
    let mut queue: VecDeque<(usize, usize)> = VecDeque::new();
    let mut candidates = Vec::new();

    let max_side_limit = ((aw.max(ah) as f32) * 0.35).round() as usize;
    let max_side_limit = max_side_limit.clamp(40, 120);
    let max_area_limit = ((aw * ah) as f32 * 0.42) as usize;

    for sy in 0..ah {
        for sx in 0..aw {
            let start_idx = sy * aw + sx;
            if fg[start_idx] == 0 || visited[start_idx] != 0 {
                continue;
            }
            visited[start_idx] = 1;
            queue.clear();
            queue.push_back((sx, sy));

            let mut min_x = sx;
            let mut max_x = sx;
            let mut min_y = sy;
            let mut max_y = sy;
            let mut area = 0usize;

            while let Some((cx, cy)) = queue.pop_front() {
                area += 1;
                if cx < min_x {
                    min_x = cx;
                }
                if cx > max_x {
                    max_x = cx;
                }
                if cy < min_y {
                    min_y = cy;
                }
                if cy > max_y {
                    max_y = cy;
                }

                if cx > 0 {
                    let ni = cy * aw + (cx - 1);
                    if fg[ni] != 0 && visited[ni] == 0 {
                        visited[ni] = 1;
                        queue.push_back((cx - 1, cy));
                    }
                }
                if cx + 1 < aw {
                    let ni = cy * aw + (cx + 1);
                    if fg[ni] != 0 && visited[ni] == 0 {
                        visited[ni] = 1;
                        queue.push_back((cx + 1, cy));
                    }
                }
                if cy > 0 {
                    let ni = (cy - 1) * aw + cx;
                    if fg[ni] != 0 && visited[ni] == 0 {
                        visited[ni] = 1;
                        queue.push_back((cx, cy - 1));
                    }
                }
                if cy + 1 < ah {
                    let ni = (cy + 1) * aw + cx;
                    if fg[ni] != 0 && visited[ni] == 0 {
                        visited[ni] = 1;
                        queue.push_back((cx, cy + 1));
                    }
                }
            }

            let bw = max_x - min_x + 1;
            let bh = max_y - min_y + 1;
            let min_side = bw.min(bh);
            let max_side = bw.max(bh);
            if min_side < 14 || max_side > max_side_limit || bw * bh > max_area_limit {
                continue;
            }

            let aspect = bw as f32 / bh as f32;
            if !(0.72..=1.38).contains(&aspect) {
                continue;
            }

            let fill_ratio = area as f32 / (bw * bh) as f32;
            if fill_ratio < 0.48 {
                continue;
            }

            let rect = RectPx {
                x: min_x,
                y: min_y,
                w: bw,
                h: bh,
            };

            let core_ratio = inner_core_fg_ratio(fg, aw, rect);
            if core_ratio < 0.45 {
                continue;
            }

            if !has_detached_border(raw, bgs, aw, ah, rect) {
                continue;
            }

            let (color_std, mean_sat) = measure_box_visual_stats(raw, aw, rect);
            if color_std < 18.0 && mean_sat < 0.24 {
                continue;
            }

            let is_rich_photo = color_std >= 28.0 && fill_ratio >= 0.58;
            let is_colored_initial =
                mean_sat >= 0.28 && fill_ratio >= 0.68 && (0.82..=1.22).contains(&aspect);

            candidates.push(CandidateBlob {
                x: min_x,
                y: min_y,
                w: bw,
                h: bh,
                has_adjacent_text: false,
                is_rich_photo,
                is_colored_initial,
            });
        }
    }

    candidates
}

fn inner_core_fg_ratio(fg: &[u8], aw: usize, r: RectPx) -> f32 {
    let ix0 = r.x + r.w / 5;
    let ix1 = r.x + r.w - r.w / 5;
    let iy0 = r.y + r.h / 5;
    let iy1 = r.y + r.h - r.h / 5;
    if ix1 <= ix0 || iy1 <= iy0 {
        return 1.0;
    }
    let mut on = 0usize;
    let mut total = 0usize;
    for y in iy0..iy1 {
        for x in ix0..ix1 {
            total += 1;
            if fg[y * aw + x] != 0 {
                on += 1;
            }
        }
    }
    on as f32 / total.max(1) as f32
}

fn has_detached_border(
    raw: &[u8],
    bgs: &TileBackgrounds,
    aw: usize,
    ah: usize,
    r: RectPx,
) -> bool {
    let mut bg_hits = 0usize;
    let mut total = 0usize;
    let margin = 2usize;

    let mut check = |x: usize, y: usize| {
        total += 1;
        let c = rgb_at(raw, aw, x, y);
        let bg = bgs.at(x, y);
        if color_dist(c, bg) <= FG_COLOR_DIST_THRESHOLD + 8 {
            bg_hits += 1;
        }
    };

    if r.y >= margin {
        let y = r.y - margin;
        for x in (r.x..(r.x + r.w)).step_by(2) {
            check(x, y);
        }
    }
    if r.y + r.h + margin < ah {
        let y = r.y + r.h + margin;
        for x in (r.x..(r.x + r.w)).step_by(2) {
            check(x, y);
        }
    }
    if r.x >= margin {
        let x = r.x - margin;
        for y in (r.y..(r.y + r.h)).step_by(2) {
            check(x, y);
        }
    }
    if r.x + r.w + margin < aw {
        let x = r.x + r.w + margin;
        for y in (r.y..(r.y + r.h)).step_by(2) {
            check(x, y);
        }
    }

    if total == 0 {
        return false;
    }
    bg_hits * 100 >= total * 55
}

fn measure_box_visual_stats(raw: &[u8], aw: usize, r: RectPx) -> (f32, f32) {
    let mut sum_r = 0.0f64;
    let mut sum_g = 0.0f64;
    let mut sum_b = 0.0f64;
    let mut sum_r2 = 0.0f64;
    let mut sum_g2 = 0.0f64;
    let mut sum_b2 = 0.0f64;
    let mut sum_sat = 0.0f64;
    let mut count = 0.0f64;

    let ix0 = r.x + r.w / 10;
    let ix1 = (r.x + r.w).saturating_sub(r.w / 10).max(ix0 + 1);
    let iy0 = r.y + r.h / 10;
    let iy1 = (r.y + r.h).saturating_sub(r.h / 10).max(iy0 + 1);

    for y in (iy0..iy1).step_by(2) {
        for x in (ix0..ix1).step_by(2) {
            let idx = (y * aw + x) * 3;
            let r = f64::from(raw[idx]);
            let g = f64::from(raw[idx + 1]);
            let b = f64::from(raw[idx + 2]);
            sum_r += r;
            sum_g += g;
            sum_b += b;
            sum_r2 += r * r;
            sum_g2 += g * g;
            sum_b2 += b * b;
            let max_c = r.max(g).max(b);
            let min_c = r.min(g).min(b);
            if max_c > 1.0 {
                sum_sat += (max_c - min_c) / max_c;
            }
            count += 1.0;
        }
    }

    if count <= 1.0 {
        return (0.0, 0.0);
    }
    let var_r = (sum_r2 / count - (sum_r / count).powi(2)).max(0.0);
    let var_g = (sum_g2 / count - (sum_g / count).powi(2)).max(0.0);
    let var_b = (sum_b2 / count - (sum_b / count).powi(2)).max(0.0);
    let std = ((var_r + var_g + var_b) / 3.0).sqrt() as f32;
    let mean_sat = (sum_sat / count) as f32;
    (std, mean_sat)
}

fn analyze_ocr_context(
    bx: usize,
    by: usize,
    bw: usize,
    bh: usize,
    ocr_px: &[PixelOcrBox],
) -> (usize, usize, bool) {
    let left = bx as f32;
    let top = by as f32;
    let right = (bx + bw) as f32;
    let bottom = (by + bh) as f32;
    let bw_f = bw as f32;
    let bh_f = bh as f32;

    let mut chars_inside = 0usize;
    let mut blocks_inside = 0usize;
    let mut has_adjacent_text = false;

    for b in ocr_px {
        let ov_x = (right.min(b.right) - left.max(b.left)).max(0.0);
        let ov_y = (bottom.min(b.bottom) - top.max(b.top)).max(0.0);
        let b_area = ((b.right - b.left) * (b.bottom - b.top)).max(1.0);
        let overlap_frac = (ov_x * ov_y) / b_area;

        if overlap_frac >= 0.45 {
            chars_inside += b.char_count;
            blocks_inside += 1;
            continue;
        }

        let vertical_close = ov_y > 0.0
            || (b.top - top).abs() <= bh_f * 0.65
            || (b.bottom - bottom).abs() <= bh_f * 0.5;
        if !vertical_close {
            continue;
        }

        let gap_right = b.left - right;
        if gap_right >= -bw_f * 0.15 && gap_right <= bw_f * 2.4 {
            has_adjacent_text = true;
            continue;
        }

        let gap_left = left - b.right;
        if gap_left >= -bw_f * 0.15 && gap_left <= bw_f * 3.2 {
            has_adjacent_text = true;
        }
    }

    (chars_inside, blocks_inside, has_adjacent_text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgb;

    fn make_block(x: f64, y: f64, w: f64, h: f64, text: &str) -> OcrBlock {
        OcrBlock {
            text: text.to_string(),
            x,
            y,
            width: w,
            height: h,
            bg_color: "transparent".to_string(),
            text_color: "transparent".to_string(),
            spans: Vec::new(),
        }
    }

    fn draw_photo_avatar(img: &mut RgbImage, x0: u32, y0: u32, size: u32) {
        for dy in 0..size {
            for dx in 0..size {
                let r = ((dx * 255) / size.max(1)) as u8;
                let g = ((dy * 210) / size.max(1)) as u8;
                let b = (180u32.saturating_sub(dx * 2)).min(255) as u8;
                img.put_pixel(x0 + dx, y0 + dy, Rgb([r, g, b]));
            }
        }
    }

    fn draw_colored_circle_avatar(img: &mut RgbImage, x0: u32, y0: u32, size: u32, color: [u8; 3]) {
        let half = size as f32 / 2.0;
        let r2 = (half - 1.0) * (half - 1.0);
        for dy in 0..size {
            for dx in 0..size {
                let cx = dx as f32 - half + 0.5;
                let cy = dy as f32 - half + 0.5;
                if cx * cx + cy * cy <= r2 {
                    img.put_pixel(x0 + dx, y0 + dy, Rgb(color));
                }
            }
        }
    }

    #[test]
    fn detects_chat_avatars_and_sender_names_stripping_timestamps() {
        let mut img = RgbImage::from_pixel(500, 360, Rgb([237, 237, 237]));
        // Two incoming left avatars + one outgoing right avatar
        draw_photo_avatar(&mut img, 20, 30, 44);
        draw_colored_circle_avatar(&mut img, 20, 120, 44, [45, 115, 240]);
        draw_photo_avatar(&mut img, 430, 210, 44);

        let blocks = vec![
            // Group chat row 1: nickname + timestamp on top, message bubble below
            make_block(80.0 / 500.0, 28.0 / 360.0, 140.0 / 500.0, 16.0 / 360.0, "William 10:23"),
            make_block(80.0 / 500.0, 50.0 / 360.0, 200.0 / 500.0, 20.0 / 360.0, "下午两点开会吗？"),
            // Group chat row 2: initial inside colored circle + nickname on top + message below
            make_block(26.0 / 500.0, 132.0 / 360.0, 28.0 / 500.0, 20.0 / 360.0, "李"),
            make_block(80.0 / 500.0, 118.0 / 360.0, 110.0 / 500.0, 16.0 / 360.0, "产品-老王"),
            make_block(80.0 / 500.0, 140.0 / 360.0, 200.0 / 500.0, 20.0 / 360.0, "没问题，准时到"),
            // Outgoing message on right
            make_block(260.0 / 500.0, 214.0 / 360.0, 150.0 / 500.0, 20.0 / 360.0, "好的没问题"),
        ];

        let det = detect_visual_chat_elements_in_rgb(&img, &blocks);
        assert_eq!(det.avatars.len(), 3, "expected 3 chat avatars, got {:?}", det.avatars);
        assert!(det.avatars.iter().all(|r| r.kind == PrivacyKind::Avatar));
        assert_eq!(det.chat_names.len(), 2, "expected 2 sender names, got {:?}", det.chat_names);
        assert!(det.chat_names.iter().all(|r| r.kind == PrivacyKind::Person));
        // "William 10:23" should mask only "William" (narrower than the full 140px block).
        let william = &det.chat_names[0];
        assert!(william.width < 140.0 / 500.0, "timestamp should be stripped: {william:?}");
    }

    #[test]
    fn remaps_word_boxes_in_a_detail_crop() {
        use crate::translate::ocr::OcrSpan;
        let pixels = vec![255; 100 * 50 * 4];
        let image = PrivacyImage::from_bgra(&pixels, 100, 50).unwrap();
        let mut block = make_block(0.30, 0.30, 0.20, 0.20, "林 好");
        block.spans.push(OcrSpan {
            start: 0,
            end: "林".len(),
            x: 0.32,
            y: 0.32,
            width: 0.08,
            height: 0.10,
        });
        let cropped = crop_ocr_blocks(
            image,
            RectPx {
                x: 25,
                y: 10,
                w: 50,
                h: 25,
            },
            &[block],
        );
        let local = &cropped[0];
        let mask = region_for_bytes(local, &local.text, 0, "林".len(), PrivacyKind::Person);
        assert!((mask.x - 0.14).abs() < 1e-9);
        assert!((mask.y - 0.24).abs() < 1e-9);
        assert!((mask.width - 0.16).abs() < 1e-9);
        assert!((mask.height - 0.20).abs() < 1e-9);
    }

    #[test]
    fn recovers_small_avatars_near_ocr_anchors_in_a_wide_capture() {
        let (width, height) = (3200, 900);
        let mut rgb = RgbImage::from_pixel(width, height, Rgb([237, 237, 237]));
        draw_colored_circle_avatar(&mut rgb, 60, 80, 44, [45, 115, 240]);
        draw_colored_circle_avatar(&mut rgb, 60, 170, 44, [220, 73, 53]);
        let blocks: Vec<_> = [80.0, 170.0].into_iter().map(|top| {
            make_block(114.0 / f64::from(width), top / f64::from(height),
                       100.0 / f64::from(width), 20.0 / f64::from(height), "Alice")
        }).collect();
        let pixels: Vec<_> = rgb.pixels().flat_map(|rgb| [rgb[2], rgb[1], rgb[0], 255]).collect();
        let image = PrivacyImage::from_bgra(&pixels, width, height).unwrap();

        assert!(finish_chat(prepare_visual_chat(image), &blocks).avatars.is_empty());
        let result = detect_visual_chat_elements(image, prepare_visual_chat(image), &blocks);
        for y in [102.0, 192.0] {
            let x = 82.0 / f64::from(width);
            let y = y / f64::from(height);
            assert!(result.avatars.iter().any(|r|
                r.x <= x && x <= r.x + r.width && r.y <= y && y <= r.y + r.height
            ), "missing small avatar at normalized y={y}: {:?}", result.avatars);
        }
    }

    #[test]
    fn clipped_chat_lines_filter_glyphs_without_hiding_the_sender() {
        let (width, height) = (800, 320);
        let pixels = vec![237; (width * height * 4) as usize];
        let image = PrivacyImage::from_bgra(&pixels, width, height).unwrap();
        let tile = RectPx { x: 0, y: 0, w: 384, h: 256 };
        let line = |x, y, w, h, text| {
            make_block(x / 800.0, y / 320.0, w / 800.0, h / 320.0, text)
        };
        let blocks = [
            line(120.0, 40.0, 140.0, 24.0, "Alice 10:23"),
            line(120.0, 140.0, 630.0, 40.0, "我可以先看一下这个问题"),
            line(120.0, 200.0, 470.0, 40.0, "等我收集完日志再回复"),
        ];
        let local = crop_ocr_blocks(image, tile, &blocks);
        assert_eq!(local.len(), 3);
        assert!(local[1].x + local[1].width > 1.0);

        let candidate = |x, y, size| CandidateBlob {
            x, y, w: size, h: size, has_adjacent_text: false,
            is_rich_photo: true, is_colored_initial: false,
        };
        let mut prepared = prepare_chat_rgb(sample_rgb(image, tile));
        // The two glyph-shaped components line up vertically and otherwise look like avatars.
        prepared.candidates = vec![candidate(27, 36, 78), candidate(164, 144, 32), candidate(164, 204, 32)];
        let detections = finish_chat(prepared, &local);
        assert_eq!(detections.avatars.len(), 1);
        assert!(detections.avatars[0].x < 0.1);
        assert_eq!(detections.chat_names.len(), 1);
        assert!(detections.chat_names[0].y < 0.2);
    }

    #[test]
    fn does_not_mask_one_on_one_bubble_when_no_sender_name_exists() {
        let mut img = RgbImage::from_pixel(500, 240, Rgb([237, 237, 237]));
        draw_photo_avatar(&mut img, 20, 40, 44);
        // Draw a distinct white message bubble centered vertically beside the avatar (WeChat 1-on-1).
        for y in 42..82 {
            for x in 76..290 {
                img.put_pixel(x, y, Rgb([255, 255, 255]));
            }
        }
        let blocks = vec![make_block(
            86.0 / 500.0,
            52.0 / 240.0,
            190.0 / 500.0,
            20.0 / 240.0,
            "你好，明天开会吗？",
        )];

        let det = detect_visual_chat_elements_in_rgb(&img, &blocks);
        assert_eq!(det.avatars.len(), 1);
        assert!(
            det.chat_names.is_empty(),
            "1-on-1 message bubble should not be misclassified as username: {:?}",
            det.chat_names
        );
    }

    #[test]
    fn ignores_horizontal_toolbar_icon_row() {
        let mut img = RgbImage::from_pixel(500, 200, Rgb([245, 245, 245]));
        for i in 0..5u32 {
            draw_photo_avatar(&mut img, 24 + i * 64, 40, 36);
        }
        let det = detect_visual_chat_elements_in_rgb(&img, &[]);
        assert!(det.avatars.is_empty(), "toolbar icon row should not be treated as avatars");
    }

    #[test]
    fn ignores_gray_keycap_or_text_button() {
        let mut img = RgbImage::from_pixel(400, 200, Rgb([250, 250, 250]));
        for y in 40..80 {
            for x in 30..70 {
                img.put_pixel(x, y, Rgb([200, 200, 200]));
            }
        }
        let blocks = vec![
            make_block(34.0 / 400.0, 50.0 / 200.0, 30.0 / 400.0, 18.0 / 200.0, "OK"),
            make_block(84.0 / 400.0, 50.0 / 200.0, 120.0 / 400.0, 18.0 / 200.0, "确认提交"),
        ];
        let det = detect_visual_chat_elements_in_rgb(&img, &blocks);
        assert!(det.avatars.is_empty(), "flat gray button should not be treated as avatar");
    }
}
