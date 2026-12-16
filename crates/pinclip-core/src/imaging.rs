use std::borrow::Cow;
use std::fs;
use std::io::Cursor;
use std::path::{Path, PathBuf};

use arboard::{Clipboard, ImageData};
use base64::Engine;
use chrono::Local;
use image::codecs::png::{CompressionType, FilterType as PngFilter, PngEncoder};
use image::{imageops, ColorType, ImageEncoder, RgbaImage};
use serde::{Deserialize, Serialize};
#[cfg(not(target_os = "macos"))]
use xcap::Monitor;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CropRect {
    /// Normalized 0.0..1.0 coordinates relative to the captured monitor image.
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CapturedMonitorInfo {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub scale_factor: f32,
    pub image_width: u32,
    pub image_height: u32,
    pub png_path: String,
}

pub fn encode_fast_png(img: &RgbaImage) -> Result<Vec<u8>, String> {
    let mut buf = Vec::with_capacity((img.width() * img.height() / 2) as usize);
    let cursor = Cursor::new(&mut buf);
    let encoder =
        PngEncoder::new_with_quality(cursor, CompressionType::Fast, PngFilter::NoFilter);
    encoder
        .write_image(img.as_raw(), img.width(), img.height(), ColorType::Rgba8.into())
        .map_err(|e| format!("编码截图 PNG 失败: {e}"))?;
    Ok(buf)
}

pub fn decode_png_base64(input: &str) -> Result<(Vec<u8>, RgbaImage), String> {
    let raw_b64 = input
        .strip_prefix("data:image/png;base64,")
        .unwrap_or(input);
    let png_bytes = base64::engine::general_purpose::STANDARD
        .decode(raw_b64)
        .map_err(|e| format!("解析 PNG Base64 失败: {e}"))?;
    let rgba = image::load_from_memory(&png_bytes)
        .map_err(|e| format!("解码 PNG 图片失败: {e}"))?
        .to_rgba8();
    Ok((png_bytes, rgba))
}

pub fn write_png_bytes_to_clipboard(png_bytes: &[u8]) -> Result<(), String> {
    let rgba = image::load_from_memory(png_bytes)
        .map_err(|e| format!("解码 PNG 失败: {e}"))?
        .to_rgba8();
    let (w, h) = rgba.dimensions();
    let raw_bytes = rgba.into_raw();

    let mut last_err = String::new();
    for attempt in 0..5 {
        match Clipboard::new() {
            Ok(mut cb) => match cb.set_image(ImageData {
                width: w as usize,
                height: h as usize,
                bytes: Cow::Borrowed(&raw_bytes),
            }) {
                Ok(()) => return Ok(()),
                Err(e) => last_err = format!("写入图片到剪贴板失败: {e}"),
            },
            Err(e) => last_err = format!("访问系统剪贴板失败: {e}"),
        }
        if attempt < 4 {
            std::thread::sleep(std::time::Duration::from_millis(25 * (attempt as u64 + 1)));
        }
    }
    Err(last_err)
}

pub fn save_png_bytes_to_desktop(png_bytes: &[u8]) -> Result<String, String> {
    let target_dir = resolve_desktop_dir().ok_or_else(|| "无法解析桌面保存目录".to_string())?;
    save_png_bytes_to_dir(&target_dir, png_bytes)
}

pub fn save_png_bytes_to_dir(target_dir: &Path, png_bytes: &[u8]) -> Result<String, String> {
    fs::create_dir_all(target_dir).map_err(|e| format!("创建保存目录失败: {e}"))?;
    let base_name = format!("PinClip_{}", Local::now().format("%Y%m%d_%H%M%S"));
    let mut full_path = target_dir.join(format!("{base_name}.png"));
    if full_path.exists() {
        full_path = target_dir.join(format!(
            "PinClip_{}.png",
            Local::now().format("%Y%m%d_%H%M%S_%3f")
        ));
    }
    fs::write(&full_path, png_bytes).map_err(|e| format!("写入 PNG 文件失败: {e}"))?;
    Ok(full_path.to_string_lossy().to_string())
}

fn resolve_desktop_dir() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        if let Ok(profile) = std::env::var("USERPROFILE") {
            let desktop = PathBuf::from(&profile).join("Desktop");
            if desktop.exists() {
                return Some(desktop);
            }
            return Some(PathBuf::from(profile));
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        if let Ok(home) = std::env::var("HOME") {
            let desktop = PathBuf::from(&home).join("Desktop");
            if desktop.exists() {
                return Some(desktop);
            }
            return Some(PathBuf::from(home));
        }
    }
    None
}

pub fn crop_png_file(png_path: &Path, rect: &CropRect) -> Result<(RgbaImage, Vec<u8>), String> {
    let bytes = fs::read(png_path).map_err(|e| format!("读取截图文件失败: {e}"))?;
    let img = image::load_from_memory(&bytes)
        .map_err(|e| format!("解码截图失败: {e}"))?
        .to_rgba8();

    let img_w = img.width();
    let img_h = img.height();
    let x0 = (rect.x.clamp(0.0, 1.0) * img_w as f64).round() as u32;
    let y0 = (rect.y.clamp(0.0, 1.0) * img_h as f64).round() as u32;
    let x1 = ((rect.x + rect.width).clamp(0.0, 1.0) * img_w as f64).round() as u32;
    let y1 = ((rect.y + rect.height).clamp(0.0, 1.0) * img_h as f64).round() as u32;

    let crop_w = x1.saturating_sub(x0).max(1).min(img_w.saturating_sub(x0));
    let crop_h = y1.saturating_sub(y0).max(1).min(img_h.saturating_sub(y0));
    if crop_w < 4 || crop_h < 4 {
        return Err("选区太小，请重新框选区域".to_string());
    }

    let cropped = imageops::crop_imm(&img, x0, y0, crop_w, crop_h).to_image();
    let png_bytes = encode_fast_png(&cropped)?;
    Ok((cropped, png_bytes))
}

/// Captures the monitor containing `(cursor_x, cursor_y)` (or the primary monitor) and saves a
/// temporary PNG so native UIs can display it directly without Base64 overhead.
#[cfg(not(target_os = "macos"))]
pub fn capture_monitor_to_temp(
    cursor_x: Option<i32>,
    cursor_y: Option<i32>,
) -> Result<CapturedMonitorInfo, String> {
    if !check_screen_recording(true) {
        return Err(
            "请先在「系统设置 → 隐私与安全性 → 录屏与系统录音」开启权限后重试".to_string(),
        );
    }

    let monitors = Monitor::all().map_err(|e| format!("获取显示器列表失败: {e}"))?;
    if monitors.is_empty() {
        return Err("未检测到可用显示器".to_string());
    }

    let chosen = if let (Some(cx), Some(cy)) = (cursor_x, cursor_y) {
        monitors
            .iter()
            .find(|m| {
                let mx = m.x().unwrap_or(0);
                let my = m.y().unwrap_or(0);
                let mw = m.width().unwrap_or(0) as i32;
                let mh = m.height().unwrap_or(0) as i32;
                cx >= mx && cx < mx + mw && cy >= my && cy < my + mh
            })
            .cloned()
    } else {
        None
    }
    .or_else(|| {
        monitors
            .iter()
            .find(|m| m.is_primary().unwrap_or(false))
            .cloned()
    })
    .unwrap_or_else(|| monitors[0].clone());

    let captured = chosen
        .capture_image()
        .map_err(|e| format!("截屏失败: {e}"))?;
    let png_bytes = encode_fast_png(&captured)?;

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = std::env::temp_dir().join(format!(
        "pinclip_screen_{}_{nanos}.png",
        std::process::id()
    ));
    fs::write(&tmp_path, &png_bytes).map_err(|e| format!("写入临时截屏文件失败: {e}"))?;

    Ok(CapturedMonitorInfo {
        x: chosen.x().unwrap_or(0),
        y: chosen.y().unwrap_or(0),
        width: chosen.width().unwrap_or(captured.width()),
        height: chosen.height().unwrap_or(captured.height()),
        scale_factor: chosen.scale_factor().unwrap_or(1.0),
        image_width: captured.width(),
        image_height: captured.height(),
        png_path: tmp_path.to_string_lossy().to_string(),
    })
}

#[cfg(target_os = "macos")]
pub fn capture_monitor_to_temp(
    _cursor_x: Option<i32>,
    _cursor_y: Option<i32>,
) -> Result<CapturedMonitorInfo, String> {
    Err("macOS uses native /usr/sbin/screencapture for interactive screen capture".to_string())
}

#[cfg(target_os = "macos")]
pub fn check_screen_recording(prompt: bool) -> bool {
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGPreflightScreenCaptureAccess() -> bool;
        fn CGRequestScreenCaptureAccess() -> bool;
    }

    unsafe {
        if CGPreflightScreenCaptureAccess() {
            return true;
        }
        if prompt {
            CGRequestScreenCaptureAccess()
        } else {
            false
        }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn check_screen_recording(_prompt: bool) -> bool {
    true
}
