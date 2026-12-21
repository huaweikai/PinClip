use image::RgbaImage;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OcrBlock {
    pub text: String,
    /// Normalized 0.0..1.0 top-left coordinates relative to the cropped image.
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub bg_color: String,
    pub text_color: String,
}

#[derive(Debug, Deserialize)]
struct RawOcrBlock {
    text: String,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

#[cfg(target_os = "macos")]
extern "C" {
    fn pinclip_core_vision_ocr_png(
        data: *const u8,
        len: usize,
        out_error: *mut *mut std::ffi::c_char,
    ) -> *mut std::ffi::c_char;
    fn pinclip_core_vision_qr_png(
        data: *const u8,
        len: usize,
        out_error: *mut *mut std::ffi::c_char,
    ) -> *mut std::ffi::c_char;
    fn pinclip_core_free_cstr(ptr: *mut std::ffi::c_char);
}

#[cfg(target_os = "macos")]
fn recognize_raw_blocks(
    _img_width: u32,
    _img_height: u32,
    png_bytes: &[u8],
) -> Result<Vec<RawOcrBlock>, String> {
    use std::ffi::CStr;

    let mut err_ptr: *mut std::ffi::c_char = std::ptr::null_mut();
    let json_ptr =
        unsafe { pinclip_core_vision_ocr_png(png_bytes.as_ptr(), png_bytes.len(), &mut err_ptr) };

    if json_ptr.is_null() {
        let msg = if !err_ptr.is_null() {
            let s = unsafe { CStr::from_ptr(err_ptr) }
                .to_string_lossy()
                .to_string();
            unsafe { pinclip_core_free_cstr(err_ptr) };
            s
        } else {
            "Apple Vision OCR returned null".to_string()
        };
        return Err(msg);
    }

    let json_str = unsafe { CStr::from_ptr(json_ptr) }
        .to_string_lossy()
        .to_string();
    unsafe { pinclip_core_free_cstr(json_ptr) };

    serde_json::from_str::<Vec<RawOcrBlock>>(&json_str)
        .map_err(|e| format!("Failed to parse Vision OCR JSON: {e}"))
}

#[cfg(target_os = "windows")]
fn recognize_raw_blocks(
    img_width: u32,
    img_height: u32,
    png_bytes: &[u8],
) -> Result<Vec<RawOcrBlock>, String> {
    use windows::Graphics::Imaging::{BitmapDecoder, BitmapPixelFormat, SoftwareBitmap};
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::Streams::{DataWriter, InMemoryRandomAccessStream};

    let run = || -> windows::core::Result<Vec<RawOcrBlock>> {
        let stream = InMemoryRandomAccessStream::new()?;
        let writer = DataWriter::CreateDataWriter(&stream)?;
        writer.WriteBytes(png_bytes)?;
        writer.StoreAsync()?.get()?;
        writer.FlushAsync()?.get()?;
        let _ = writer.DetachStream()?;
        stream.Seek(0)?;

        let decoder = BitmapDecoder::CreateAsync(&stream)?.get()?;
        let raw_bitmap = decoder.GetSoftwareBitmapAsync()?.get()?;
        let bitmap = SoftwareBitmap::Convert(&raw_bitmap, BitmapPixelFormat::Bgra8)?;

        let engine = match OcrEngine::TryCreateFromUserProfileLanguages() {
            Ok(eng) => eng,
            Err(_) => {
                let langs = OcrEngine::AvailableRecognizerLanguages()?;
                let first = langs.GetAt(0)?;
                OcrEngine::TryCreateFromLanguage(&first)?
            }
        };

        let result = engine.RecognizeAsync(&bitmap)?.get()?;
        let lines = result.Lines()?;
        let w = img_width.max(1) as f64;
        let h = img_height.max(1) as f64;
        let mut blocks = Vec::new();

        for line in lines {
            let text = line.Text()?.to_string();
            if text.trim().is_empty() {
                continue;
            }
            let words = line.Words()?;
            let mut min_x = f32::MAX;
            let mut min_y = f32::MAX;
            let mut max_x = 0.0f32;
            let mut max_y = 0.0f32;
            let mut has_word = false;

            for word in words {
                let rect = word.BoundingRect()?;
                min_x = min_x.min(rect.X);
                min_y = min_y.min(rect.Y);
                max_x = max_x.max(rect.X + rect.Width);
                max_y = max_y.max(rect.Y + rect.Height);
                has_word = true;
            }

            if has_word && max_x > min_x && max_y > min_y {
                blocks.push(RawOcrBlock {
                    text,
                    x: (min_x as f64) / w,
                    y: (min_y as f64) / h,
                    width: ((max_x - min_x) as f64) / w,
                    height: ((max_y - min_y) as f64) / h,
                });
            }
        }

        Ok(blocks)
    };

    run().map_err(|e| {
        format!("Windows OCR failed (ensure Windows OCR language pack is installed): {e}")
    })
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn recognize_raw_blocks(
    _img_width: u32,
    _img_height: u32,
    _png_bytes: &[u8],
) -> Result<Vec<RawOcrBlock>, String> {
    Err("Local OCR is currently supported on macOS (Apple Vision) and Windows (WinRT OCR)"
        .to_string())
}

fn sort_blocks_reading_order(mut blocks: Vec<RawOcrBlock>) -> Vec<RawOcrBlock> {
    blocks.sort_by(|a, b| a.y.total_cmp(&b.y).then_with(|| a.x.total_cmp(&b.x)));

    let mut lines: Vec<Vec<RawOcrBlock>> = Vec::new();
    for block in blocks {
        if let Some(last_line) = lines.last_mut() {
            let ref_block = &last_line[0];
            let tol = ref_block.height.max(block.height) * 0.5;
            if (block.y - ref_block.y).abs() <= tol {
                last_line.push(block);
                continue;
            }
        }
        lines.push(vec![block]);
    }

    let mut ordered = Vec::new();
    for mut line in lines {
        line.sort_by(|a, b| a.x.total_cmp(&b.x));
        ordered.extend(line);
    }
    ordered
}

pub fn recognize_png_text_only(png_bytes: &[u8]) -> Result<Vec<OcrBlock>, String> {
    #[cfg(target_os = "macos")]
    let raw_blocks = recognize_raw_blocks(0, 0, png_bytes)?;

    #[cfg(not(target_os = "macos"))]
    let raw_blocks = {
        let dyn_img =
            image::load_from_memory(png_bytes).map_err(|e| format!("解析图片失败: {e}"))?;
        recognize_raw_blocks(dyn_img.width(), dyn_img.height(), png_bytes)?
    };

    let ordered = sort_blocks_reading_order(raw_blocks);
    let blocks = ordered
        .into_iter()
        .filter(|b| !b.text.trim().is_empty())
        .map(|b| {
            let x = b.x.clamp(0.0, 1.0);
            let y = b.y.clamp(0.0, 1.0);
            let width = b.width.clamp(0.0, 1.0 - x);
            let height = b.height.clamp(0.0, 1.0 - y);

            OcrBlock {
                text: b.text.trim().to_string(),
                x,
                y,
                width,
                height,
                bg_color: "transparent".to_string(),
                text_color: "transparent".to_string(),
            }
        })
        .collect();

    Ok(blocks)
}

pub fn recognize_image(img: &RgbaImage, png_bytes: &[u8]) -> Result<Vec<OcrBlock>, String> {
    let raw_blocks =
        sort_blocks_reading_order(recognize_raw_blocks(img.width(), img.height(), png_bytes)?);
    let img_w = img.width().max(1) as f64;
    let img_h = img.height().max(1) as f64;

    let blocks = raw_blocks
        .into_iter()
        .filter(|b| !b.text.trim().is_empty())
        .map(|b| {
            let x = b.x.clamp(0.0, 1.0);
            let y = b.y.clamp(0.0, 1.0);
            let width = b.width.clamp(0.0, 1.0 - x);
            let height = b.height.clamp(0.0, 1.0 - y);
            let (bg_color, text_color) = sample_box_colors(img, x, y, width, height, img_w, img_h);

            OcrBlock {
                text: b.text.trim().to_string(),
                x,
                y,
                width,
                height,
                bg_color,
                text_color,
            }
        })
        .collect();

    Ok(blocks)
}

fn sample_box_colors(
    img: &RgbaImage,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    img_w: f64,
    img_h: f64,
) -> (String, String) {
    let x0 = ((x * img_w).floor() as i32 - 2).clamp(0, img.width() as i32 - 1) as u32;
    let y0 = ((y * img_h).floor() as i32 - 2).clamp(0, img.height() as i32 - 1) as u32;
    let x1 = (((x + w) * img_w).ceil() as i32 + 2).clamp(0, img.width() as i32 - 1) as u32;
    let y1 = (((y + h) * img_h).ceil() as i32 + 2).clamp(0, img.height() as i32 - 1) as u32;

    let mut rs = Vec::with_capacity(64);
    let mut gs = Vec::with_capacity(64);
    let mut bs = Vec::with_capacity(64);

    let step_x = ((x1.saturating_sub(x0)) / 16).max(1);
    let step_y = ((y1.saturating_sub(y0)) / 8).max(1);

    let mut push_px = |px: u32, py: u32| {
        let p = img.get_pixel(px, py);
        rs.push(p[0]);
        gs.push(p[1]);
        bs.push(p[2]);
    };

    let mut cx = x0;
    while cx <= x1 {
        push_px(cx, y0);
        push_px(cx, y1);
        cx = cx.saturating_add(step_x);
        if cx == x1 {
            push_px(cx, y0);
            push_px(cx, y1);
            break;
        }
    }

    let mut cy = y0;
    while cy <= y1 {
        push_px(x0, cy);
        push_px(x1, cy);
        cy = cy.saturating_add(step_y);
        if cy == y1 {
            push_px(x0, cy);
            push_px(x1, cy);
            break;
        }
    }

    if rs.is_empty() {
        return ("rgba(24, 24, 27, 0.92)".to_string(), "#f8fafc".to_string());
    }

    rs.sort_unstable();
    gs.sort_unstable();
    bs.sort_unstable();

    let mid = rs.len() / 2;
    let r = rs[mid];
    let g = gs[mid];
    let b = bs[mid];

    let lum = 0.299 * (r as f64) + 0.587 * (g as f64) + 0.114 * (b as f64);
    let text_color = if lum > 145.0 {
        "#111827".to_string()
    } else {
        "#f8fafc".to_string()
    };

    (format!("rgba({r}, {g}, {b}, 0.94)"), text_color)
}

/// Detects QR codes / barcodes in PNG/JPEG image bytes and returns unique non-empty payloads.
#[cfg(target_os = "macos")]
pub fn detect_qr_in_png_bytes(png_bytes: &[u8]) -> Result<Vec<String>, String> {
    use std::ffi::CStr;

    if png_bytes.is_empty() {
        return Ok(Vec::new());
    }
    let mut err_ptr: *mut std::ffi::c_char = std::ptr::null_mut();
    let json_ptr =
        unsafe { pinclip_core_vision_qr_png(png_bytes.as_ptr(), png_bytes.len(), &mut err_ptr) };

    if json_ptr.is_null() {
        let msg = if !err_ptr.is_null() {
            let s = unsafe { CStr::from_ptr(err_ptr) }
                .to_string_lossy()
                .to_string();
            unsafe { pinclip_core_free_cstr(err_ptr) };
            s
        } else {
            "Apple Vision QR detection returned null".to_string()
        };
        return Err(msg);
    }

    let json_str = unsafe { CStr::from_ptr(json_ptr) }
        .to_string_lossy()
        .to_string();
    unsafe { pinclip_core_free_cstr(json_ptr) };

    serde_json::from_str::<Vec<String>>(&json_str)
        .map_err(|e| format!("Failed to parse Vision QR JSON: {e}"))
}

/// Detects QR codes in PNG/JPEG image bytes on non-macOS platforms using pure-Rust `rqrr`.
#[cfg(not(target_os = "macos"))]
pub fn detect_qr_in_png_bytes(png_bytes: &[u8]) -> Result<Vec<String>, String> {
    if png_bytes.is_empty() {
        return Ok(Vec::new());
    }
    let gray = image::load_from_memory(png_bytes)
        .map_err(|e| format!("Failed to decode image for QR detection: {e}"))?
        .to_luma8();
    let mut prepared = rqrr::PreparedImage::prepare(gray);
    let grids = prepared.detect_grids();
    let mut payloads = Vec::new();
    for grid in grids {
        if let Ok((_meta, content)) = grid.decode() {
            let trimmed = content.trim();
            if !trimmed.is_empty() && !payloads.iter().any(|p: &String| p == trimmed) {
                payloads.push(trimmed.to_string());
            }
        }
    }
    Ok(payloads)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sorts_ocr_blocks_in_reading_order_deterministically() {
        let blocks = vec![
            RawOcrBlock {
                text: "World".to_string(),
                x: 0.5,
                y: 0.12,
                width: 0.2,
                height: 0.05,
            },
            RawOcrBlock {
                text: "Line 2".to_string(),
                x: 0.1,
                y: 0.4,
                width: 0.3,
                height: 0.05,
            },
            RawOcrBlock {
                text: "Hello".to_string(),
                x: 0.1,
                y: 0.1,
                width: 0.2,
                height: 0.05,
            },
        ];

        let sorted = sort_blocks_reading_order(blocks);
        let texts: Vec<&str> = sorted.iter().map(|b| b.text.as_str()).collect();
        assert_eq!(texts, vec!["Hello", "World", "Line 2"]);
    }
}
