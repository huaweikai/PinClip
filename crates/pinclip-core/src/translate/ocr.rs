use std::{borrow::Cow, path::Path};

use image::{imageops, RgbaImage};
use crate::privacy_scan::{trace_stage, PrivacyImage};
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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub spans: Vec<OcrSpan>,
}

/// A recognized character or word. Offsets are UTF-8 byte indices into the line.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OcrSpan {
    pub start: usize,
    pub end: usize,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Deserialize)]
struct RawOcrBlock {
    text: String,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    #[serde(default)]
    spans: Vec<OcrSpan>,
}

impl RawOcrBlock {
    fn trim_text(&mut self) {
        let start = self.text.len() - self.text.trim_start().len();
        let end = self.text.trim_end().len().max(start);
        self.spans
            .retain(|span| span.start >= start && span.end <= end);
        for span in &mut self.spans {
            span.start -= start;
            span.end -= start;
        }
        self.text.truncate(end);
        self.text.drain(..start);
    }
}

#[cfg(target_os = "macos")]
extern "C" {
    fn pinclip_core_vision_ocr_png(
        data: *const u8,
        len: usize,
        keep_resolution: bool,
        out_error: *mut *mut std::ffi::c_char,
    ) -> *mut std::ffi::c_char;
    fn pinclip_core_vision_ocr_bgra(
        data: *const u8,
        len: usize,
        width: usize,
        height: usize,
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
    keep_resolution: bool,
) -> Result<Vec<RawOcrBlock>, String> {
    decode_vision_blocks(|err| unsafe {
        pinclip_core_vision_ocr_png(png_bytes.as_ptr(), png_bytes.len(), keep_resolution, err)
    })
}

#[cfg(target_os = "macos")]
fn decode_vision_blocks(
    recognize: impl FnOnce(*mut *mut std::ffi::c_char) -> *mut std::ffi::c_char,
) -> Result<Vec<RawOcrBlock>, String> {
    use std::ffi::CStr;
    let mut err_ptr = std::ptr::null_mut();
    let json_ptr = recognize(&mut err_ptr);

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
    _keep_resolution: bool,
) -> Result<Vec<RawOcrBlock>, String> {
    use windows::Graphics::Imaging::{BitmapDecoder, BitmapPixelFormat, SoftwareBitmap};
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

        recognize_windows_bitmap(&bitmap, img_width, img_height)
    };

    run().map_err(windows_ocr_error)
}

#[cfg(target_os = "windows")]
fn windows_ocr_error(err: windows::core::Error) -> String {
    format!("Windows OCR failed (ensure Windows OCR language pack is installed): {err}")
}

#[cfg(target_os = "windows")]
fn recognize_windows_bitmap(
    bitmap: &windows::Graphics::Imaging::SoftwareBitmap,
    img_width: u32,
    img_height: u32,
) -> windows::core::Result<Vec<RawOcrBlock>> {
    use windows::Media::Ocr::OcrEngine;
    let engine = match OcrEngine::TryCreateFromUserProfileLanguages() {
        Ok(eng) => eng,
        Err(_) => {
            let langs = OcrEngine::AvailableRecognizerLanguages()?;
            let first = langs.GetAt(0)?;
            OcrEngine::TryCreateFromLanguage(&first)?
        }
    };

    let result = engine.RecognizeAsync(bitmap)?.get()?;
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
        let mut spans = Vec::new();
        let mut cursor = 0;

        for word in words {
            let rect = word.BoundingRect()?;
            min_x = min_x.min(rect.X);
            min_y = min_y.min(rect.Y);
            max_x = max_x.max(rect.X + rect.Width);
            max_y = max_y.max(rect.Y + rect.Height);
            has_word = true;
            let word_text = word.Text()?.to_string();
            if let Some(offset) = text[cursor..]
                .find(&word_text)
                .filter(|_| !word_text.is_empty())
            {
                let start = cursor + offset;
                cursor = start + word_text.len();
                spans.push(OcrSpan {
                    start,
                    end: cursor,
                    x: f64::from(rect.X) / w,
                    y: f64::from(rect.Y) / h,
                    width: f64::from(rect.Width) / w,
                    height: f64::from(rect.Height) / h,
                });
            }
        }

        if has_word && max_x > min_x && max_y > min_y {
            blocks.push(RawOcrBlock {
                text,
                x: (min_x as f64) / w,
                y: (min_y as f64) / h,
                width: ((max_x - min_x) as f64) / w,
                height: ((max_y - min_y) as f64) / h,
                spans,
            });
        }
    }

    Ok(blocks)
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn recognize_raw_blocks(
    _img_width: u32,
    _img_height: u32,
    _png_bytes: &[u8],
    _keep_resolution: bool,
) -> Result<Vec<RawOcrBlock>, String> {
    Err(
        "Local OCR is currently supported on macOS (Apple Vision) and Windows (WinRT OCR)"
            .to_string(),
    )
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
    recognize_png_text_only_with_pack(png_bytes, &crate::default_data_dir(), None)
}

fn recognize_system_png(png_bytes: &[u8]) -> Result<Vec<RawOcrBlock>, String> {
    #[cfg(target_os = "macos")]
    let (width, height) = (0, 0);
    #[cfg(not(target_os = "macos"))]
    let (width, height) = decode_rgba(png_bytes)?.dimensions();
    recognize_raw_blocks(width, height, png_bytes, false)
}

fn decode_rgba(bytes: &[u8]) -> Result<RgbaImage, String> {
    image::load_from_memory(bytes)
        .map(image::DynamicImage::into_rgba8)
        .map_err(|e| format!("解析图片失败: {e}"))
}

enum OcrInput<'a> {
    Encoded(&'a [u8]),
    Decoded { rgba: &'a RgbaImage, png: &'a [u8] },
    Selection(PrivacyImage<'a>),
}

impl OcrInput<'_> {
    fn rgba(&self) -> Result<Cow<'_, RgbaImage>, String> {
        match self {
            Self::Encoded(bytes) => decode_rgba(bytes).map(Cow::Owned),
            Self::Decoded { rgba, .. } => Ok(Cow::Borrowed(rgba)),
            Self::Selection(image) => {
                Ok(Cow::Owned(trace_stage("ocr_rgba_copy", || image.to_rgba())))
            }
        }
    }

    fn recognize_system(self, detailed: bool) -> Result<Vec<RawOcrBlock>, String> {
        match self {
            Self::Encoded(bytes) if detailed => recognize_system_detailed(bytes),
            Self::Encoded(bytes) => recognize_system_png(bytes),
            Self::Decoded { rgba, png } => {
                recognize_raw_blocks(rgba.width(), rgba.height(), png, false)
            }
            Self::Selection(image) => recognize_system_privacy_image(image),
        }
    }
}

fn recognize_with_backend(
    input: OcrInput<'_>,
    detailed: bool,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<RawOcrBlock>, String> {
    if crate::ocr_pack::resolve_pack(data_dir, bundled_packs_dir).is_none() {
        return input.recognize_system(detailed);
    }
    let rgba = input.rgba()?;
    let recognize = || crate::pack_worker::ocr_rgba(&rgba, detailed, data_dir, bundled_packs_dir);
    let maybe_lines = if matches!(input, OcrInput::Selection(_)) {
        trace_stage("ppocr", recognize)?
    } else {
        recognize()?
    };
    let Some(lines) = maybe_lines else {
        return input.recognize_system(detailed);
    };
    Ok(lines
        .into_iter()
        .map(|line| RawOcrBlock {
            text: line.text,
            x: line.x,
            y: line.y,
            width: line.width,
            height: line.height,
            spans: line.spans,
        })
        .collect())
}

pub fn recognize_png_text_only_with_pack(
    png_bytes: &[u8],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<OcrBlock>, String> {
    recognize_with_backend(
        OcrInput::Encoded(png_bytes),
        false,
        data_dir,
        bundled_packs_dir,
    )
    .map(text_only_blocks)
}

pub(crate) fn recognize_privacy_image(
    image: PrivacyImage<'_>,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<OcrBlock>, String> {
    recognize_with_backend(
        OcrInput::Selection(image),
        false,
        data_dir,
        bundled_packs_dir,
    )
    .map(text_only_blocks)
}

pub(crate) fn recognize_system_bgra_text(image: PrivacyImage<'_>) -> Result<Vec<OcrBlock>, String> {
    recognize_system_privacy_image(image).map(text_only_blocks)
}

fn recognize_system_privacy_image(image: PrivacyImage<'_>) -> Result<Vec<RawOcrBlock>, String> {
    #[cfg(target_os = "macos")]
    return trace_stage("vision_ocr", || {
        decode_vision_blocks(|err| unsafe {
            pinclip_core_vision_ocr_bgra(
                image.bytes().as_ptr(),
                image.bytes().len(),
                image.width() as usize,
                image.height() as usize,
                err,
            )
        })
    });

    #[cfg(target_os = "windows")]
    return trace_stage("winrt_ocr", || recognize_windows_privacy_image(image));

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    recognize_raw_blocks(image.width(), image.height(), &[], false)
}

#[cfg(target_os = "windows")]
fn recognize_windows_privacy_image(image: PrivacyImage<'_>) -> Result<Vec<RawOcrBlock>, String> {
    use windows::Graphics::Imaging::{BitmapAlphaMode, BitmapPixelFormat, SoftwareBitmap};
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::Streams::DataWriter;
    use windows::Win32::Foundation::RPC_E_CHANGED_MODE;
    use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

    struct Apartment(bool);
    impl Drop for Apartment {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }
    let initialized = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    if initialized.is_err() && initialized != RPC_E_CHANGED_MODE {
        return Err(windows_ocr_error(windows::core::Error::from_hresult(initialized)));
    }
    let _apartment = Apartment(initialized.is_ok());

    let max_edge = OcrEngine::MaxImageDimension().map_err(windows_ocr_error)?.max(1);
    let mut width = image.width();
    let mut height = image.height();
    let long_edge = width.max(height);
    let scaled;
    let pixels = if long_edge > max_edge {
        width = ((u64::from(width) * u64::from(max_edge)) / u64::from(long_edge)).max(1) as u32;
        height = ((u64::from(height) * u64::from(max_edge)) / u64::from(long_edge)).max(1) as u32;
        scaled = image.resize_bgra(width, height);
        scaled.as_slice()
    } else {
        image.bytes()
    };

    let result = (|| -> windows::core::Result<_> {
        let writer = DataWriter::new()?;
        writer.WriteBytes(pixels)?;
        let buffer = writer.DetachBuffer()?;
        let bitmap = SoftwareBitmap::CreateCopyWithAlphaFromBuffer(
            &buffer, BitmapPixelFormat::Bgra8, width as i32, height as i32, BitmapAlphaMode::Ignore,
        )?;
        recognize_windows_bitmap(&bitmap, width, height)
    })();
    result.map_err(windows_ocr_error)
}

/// High-resolution rescan preferring the optional `ocr-ppocr` ONNX pack when installed.
pub fn recognize_png_detailed_with_pack(
    png_bytes: &[u8],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<OcrBlock>, String> {
    recognize_with_backend(
        OcrInput::Encoded(png_bytes),
        true,
        data_dir,
        bundled_packs_dir,
    )
    .map(text_only_blocks)
}

pub fn recognize_png_detailed(png_bytes: &[u8]) -> Result<Vec<OcrBlock>, String> {
    recognize_png_detailed_with_pack(png_bytes, &crate::default_data_dir(), None)
}

/// Rescans in overlapping tiles and maps the geometry back to the full image.
fn recognize_system_detailed(png_bytes: &[u8]) -> Result<Vec<RawOcrBlock>, String> {
    const MAX_TILE_EDGE: u32 = 5120;
    const MAX_TILE_PIXELS: u32 = 4 * 1024 * 1024;

    #[cfg(target_os = "windows")]
    let max_edge = windows::Media::Ocr::OcrEngine::MaxImageDimension()
        .map_err(|e| format!("Failed to read the OCR image size limit: {e}"))?
        .min(MAX_TILE_EDGE);
    #[cfg(not(target_os = "windows"))]
    let max_edge = MAX_TILE_EDGE;

    let image = decode_rgba(png_bytes)?;
    let (width, height) = image.dimensions();
    if width == 0 || height == 0 || max_edge == 0 {
        return Err("Invalid image dimensions for detailed OCR".into());
    }

    // Enlarge small images within the same pixel budget to give the recognizer more pixels per glyph.
    let image = if width.max(height) <= max_edge / 2 && width * height <= MAX_TILE_PIXELS / 4 {
        imageops::resize(
            &image,
            width * 2,
            height * 2,
            imageops::FilterType::CatmullRom,
        )
    } else {
        image
    };
    let (width, height) = image.dimensions();
    let tile_width = width.min(max_edge);
    let tile_height = height.min(max_edge).min(MAX_TILE_PIXELS / tile_width);
    let mut blocks: Vec<RawOcrBlock> = Vec::new();

    for (top, overlap_y) in ocr_tiles(height, tile_height) {
        for (left, overlap_x) in ocr_tiles(width, tile_width) {
            let w = tile_width.min(width - left);
            let h = tile_height.min(height - top);
            let tile = imageops::crop_imm(&image, left, top, w, h).to_image();
            let tile_png = crate::imaging::encode_fast_png(&tile)?;

            let earlier_blocks = blocks.len();
            for mut block in recognize_raw_blocks(w, h, &tile_png, true)? {
                let x = f64::from(left) + block.x * f64::from(w);
                let y = f64::from(top) + block.y * f64::from(h);
                block.x = x / f64::from(width);
                block.y = y / f64::from(height);
                block.width *= f64::from(w) / f64::from(width);
                block.height *= f64::from(h) / f64::from(height);
                for span in &mut block.spans {
                    span.x = (f64::from(left) + span.x * f64::from(w)) / f64::from(width);
                    span.y = (f64::from(top) + span.y * f64::from(h)) / f64::from(height);
                    span.width *= f64::from(w) / f64::from(width);
                    span.height *= f64::from(h) / f64::from(height);
                }

                let overlaps_earlier_tile = (overlap_x > 0 && x < f64::from(left + overlap_x))
                    || (overlap_y > 0 && y < f64::from(top + overlap_y));
                if overlaps_earlier_tile {
                    if let Some(existing) = blocks[..earlier_blocks]
                        .iter_mut()
                        .rev()
                        .find(|other| same_text_region(other, &block))
                    {
                        if block.text.chars().count() > existing.text.chars().count() {
                            *existing = block;
                        }
                        continue;
                    }
                }
                blocks.push(block);
            }
        }
    }

    Ok(blocks)
}

fn ocr_tiles(length: u32, span: u32) -> impl Iterator<Item = (u32, u32)> {
    let overlap = (span / 4).min(192);
    std::iter::successors(Some((0, 0)), move |&(offset, _)| {
        (length - offset > span).then(|| (offset + span - overlap, overlap))
    })
}

fn same_text_region(a: &RawOcrBlock, b: &RawOcrBlock) -> bool {
    let overlap_x = (a.x + a.width).min(b.x + b.width) - a.x.max(b.x);
    let overlap_y = (a.y + a.height).min(b.y + b.height) - a.y.max(b.y);
    overlap_x > a.width.min(b.width) * 0.8 && overlap_y > a.height.min(b.height) * 0.6
}

fn text_only_blocks(raw_blocks: Vec<RawOcrBlock>) -> Vec<OcrBlock> {
    sort_blocks_reading_order(raw_blocks)
        .into_iter()
        .filter(|b| !b.text.trim().is_empty())
        .map(|mut b| {
            b.trim_text();
            let x = b.x.clamp(0.0, 1.0);
            let y = b.y.clamp(0.0, 1.0);
            let width = b.width.clamp(0.0, 1.0 - x);
            let height = b.height.clamp(0.0, 1.0 - y);

            OcrBlock {
                text: b.text,
                spans: b.spans,
                x,
                y,
                width,
                height,
                bg_color: "transparent".to_string(),
                text_color: "transparent".to_string(),
            }
        })
        .collect()
}

pub fn recognize_image(img: &RgbaImage, png_bytes: &[u8]) -> Result<Vec<OcrBlock>, String> {
    recognize_image_with_pack(img, png_bytes, &crate::default_data_dir(), None)
}

pub fn recognize_image_with_pack(
    img: &RgbaImage,
    png_bytes: &[u8],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Vec<OcrBlock>, String> {
    recognize_with_backend(
        OcrInput::Decoded {
            rgba: img,
            png: png_bytes,
        },
        false,
        data_dir,
        bundled_packs_dir,
    )
    .map(|blocks| color_sampled_blocks(img, blocks))
}

fn color_sampled_blocks(img: &RgbaImage, raw_blocks: Vec<RawOcrBlock>) -> Vec<OcrBlock> {
    let raw_blocks = sort_blocks_reading_order(raw_blocks);
    let img_w = img.width().max(1) as f64;
    let img_h = img.height().max(1) as f64;

    raw_blocks
        .into_iter()
        .filter(|b| !b.text.trim().is_empty())
        .map(|mut b| {
            b.trim_text();
            let x = b.x.clamp(0.0, 1.0);
            let y = b.y.clamp(0.0, 1.0);
            let width = b.width.clamp(0.0, 1.0 - x);
            let height = b.height.clamp(0.0, 1.0 - y);
            let (bg_color, text_color) = sample_box_colors(img, x, y, width, height, img_w, img_h);

            OcrBlock {
                text: b.text,
                spans: b.spans,
                x,
                y,
                width,
                height,
                bg_color,
                text_color,
            }
        })
        .collect()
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
            // Match Vision on macOS: whitespace is part of the encoded payload.
            if !content.is_empty() && !payloads.contains(&content) {
                payloads.push(content);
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
                spans: Vec::new(),
                text: "World".to_string(),
                x: 0.5,
                y: 0.12,
                width: 0.2,
                height: 0.05,
            },
            RawOcrBlock {
                spans: Vec::new(),
                text: "Line 2".to_string(),
                x: 0.1,
                y: 0.4,
                width: 0.3,
                height: 0.05,
            },
            RawOcrBlock {
                spans: Vec::new(),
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
