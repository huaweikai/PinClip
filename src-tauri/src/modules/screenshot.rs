use std::io::Cursor;
#[cfg(target_os = "macos")]
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use base64::Engine;
use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::{CompressionType, FilterType as PngFilter, PngEncoder};
use image::{imageops, ColorType, DynamicImage, ImageEncoder, RgbaImage};
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager};
#[cfg(target_os = "macos")]
use tauri::{LogicalPosition, LogicalSize};
#[cfg(not(target_os = "macos"))]
use tauri::{PhysicalPosition, PhysicalSize};
use xcap::Monitor;

use crate::modules::translate::{PendingTranslatePayload, TranslateManager};
use crate::windows;

#[cfg(target_os = "macos")]
static NATIVE_CAPTURE_IN_PROGRESS: AtomicBool = AtomicBool::new(false);

#[cfg(target_os = "macos")]
pub enum NativeCaptureOutcome {
    Captured(RgbaImage, Vec<u8>),
    Cancelled,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingCapturePayload {
    pub data_url: String,
    pub width: u32,
    pub height: u32,
    pub mode: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CropRect {
    /// Normalized 0.0..1.0 coordinates relative to the captured monitor image.
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

struct PendingCapture {
    /// Full Retina/native resolution image kept for crisp crop & OCR.
    image: RgbaImage,
    /// Lightweight logical-resolution JPEG data URL for overlay display on non-macOS / annotate mode.
    preview_data_url: String,
    mode: String,
}

pub struct ScreenshotManager {
    pending: Mutex<Option<PendingCapture>>,
}

impl ScreenshotManager {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            pending: Mutex::new(None),
        })
    }

    #[allow(dead_code)]
    pub fn start_capture(&self, app: &AppHandle, mode: &str) -> Result<(), String> {
        if !check_screen_recording(true) {
            return Err(
                "请先在「系统设置 → 隐私与安全性 → 录屏与系统录音」开启权限后重试".to_string(),
            );
        }

        if let Some(win) = app.get_webview_window("screenshot") {
            let _ = win.hide();
        }

        let monitor = pick_target_monitor(app)?;
        let mon_x = monitor.x().unwrap_or(0);
        let mon_y = monitor.y().unwrap_or(0);
        let mon_w = monitor.width().unwrap_or(1440);
        let mon_h = monitor.height().unwrap_or(900);

        let captured = monitor
            .capture_image()
            .map_err(|e| format!("截屏失败（请确认已授予录屏权限）: {e}"))?;

        let jpeg_bytes = encode_preview_jpeg(&captured, mon_w, mon_h)?;
        let encoded = base64::engine::general_purpose::STANDARD.encode(&jpeg_bytes);
        let preview_data_url = format!("data:image/jpeg;base64,{encoded}");

        {
            let mut guard = self
                .pending
                .lock()
                .map_err(|_| "Screenshot state lock poisoned")?;
            *guard = Some(PendingCapture {
                image: captured,
                preview_data_url,
                mode: mode.to_string(),
            });
        }

        let win = windows::ensure_screenshot_window(app).map_err(|e| e.to_string())?;
        #[cfg(target_os = "macos")]
        {
            let _ = win.set_position(LogicalPosition::new(mon_x as f64, mon_y as f64));
            let _ = win.set_size(LogicalSize::new(mon_w as f64, mon_h as f64));
        }
        #[cfg(not(target_os = "macos"))]
        {
            // On Windows/Linux, xcap reports monitor coordinates and dimensions in physical pixels.
            // Passing them as LogicalPosition/LogicalSize double-scales the overlay on HiDPI displays.
            let _ = win.set_position(PhysicalPosition::new(mon_x, mon_y));
            let _ = win.set_size(PhysicalSize::new(mon_w, mon_h));
        }
        win.show().map_err(|e| e.to_string())?;
        #[cfg(not(target_os = "macos"))]
        {
            // Re-apply physical bounds once after show in case moving to another DPI monitor triggered WM_DPICHANGED.
            let _ = win.set_position(PhysicalPosition::new(mon_x, mon_y));
            let _ = win.set_size(PhysicalSize::new(mon_w, mon_h));
        }
        win.set_focus().map_err(|e| e.to_string())?;
        let _ = win.emit("screenshot:ready", ());

        Ok(())
    }

    pub fn get_pending(&self) -> Result<Option<PendingCapturePayload>, String> {
        let guard = self
            .pending
            .lock()
            .map_err(|_| "Screenshot state lock poisoned")?;
        Ok(guard.as_ref().map(|p| PendingCapturePayload {
            data_url: p.preview_data_url.clone(),
            width: p.image.width(),
            height: p.image.height(),
            mode: p.mode.clone(),
        }))
    }

    pub fn cancel(&self, app: &AppHandle) {
        if let Ok(mut guard) = self.pending.lock() {
            *guard = None;
        }
        windows::destroy_window_async(app, "screenshot");
    }

    /// Crops the pending screenshot using normalized coordinates and immediately frees the full buffer.
    pub fn take_cropped(&self, rect: &CropRect) -> Result<(RgbaImage, Vec<u8>), String> {
        let pending = {
            let mut guard = self
                .pending
                .lock()
                .map_err(|_| "Screenshot state lock poisoned")?;
            guard
                .take()
                .ok_or_else(|| "当前没有待处理的截图缓存，请重新触发截图".to_string())?
        };

        let img_w = pending.image.width();
        let img_h = pending.image.height();
        let x0 = (rect.x.clamp(0.0, 1.0) * img_w as f64).round() as u32;
        let y0 = (rect.y.clamp(0.0, 1.0) * img_h as f64).round() as u32;
        let x1 = ((rect.x + rect.width).clamp(0.0, 1.0) * img_w as f64).round() as u32;
        let y1 = ((rect.y + rect.height).clamp(0.0, 1.0) * img_h as f64).round() as u32;

        let crop_w = x1.saturating_sub(x0).max(1).min(img_w.saturating_sub(x0));
        let crop_h = y1.saturating_sub(y0).max(1).min(img_h.saturating_sub(y0));
        if crop_w < 4 || crop_h < 4 {
            return Err("选区太小，请重新框选包含文字的区域".to_string());
        }

        let cropped = imageops::crop_imm(&pending.image, x0, y0, crop_w, crop_h).to_image();
        let png_bytes = encode_fast_png(&cropped)?;
        Ok((cropped, png_bytes))
    }
}

/// Immediately shows the cropped image in TranslateWindow with a loading indicator,
/// then performs OCR + batch translation asynchronously in the background.
pub fn dispatch_image_translate(
    app: &AppHandle,
    translate_manager: &Arc<TranslateManager>,
    cropped_img: RgbaImage,
    png_bytes: Vec<u8>,
    provider_id: Option<String>,
    target_lang: Option<String>,
) -> Result<(), String> {
    let encoded = base64::engine::general_purpose::STANDARD.encode(&png_bytes);
    let image_data_url = format!("data:image/png;base64,{encoded}");
    let image_width = cropped_img.width();
    let image_height = cropped_img.height();

    let job_id = translate_manager.next_image_job();
    translate_manager.set_pending(PendingTranslatePayload::ImageLoading {
        job_id,
        image_data_url: image_data_url.clone(),
        image_width,
        image_height,
    });
    windows::show_window(app, "translate").map_err(|e| e.to_string())?;
    let _ = app.emit("translate:pending", ());

    let tm = translate_manager.clone();
    let app_handle = app.clone();
    tauri::async_runtime::spawn(async move {
        let outcome = tm
            .translate_image(cropped_img, png_bytes, image_data_url, provider_id, target_lang)
            .await;

        if !tm.is_latest_image_job(job_id) {
            return;
        }

        match outcome {
            Ok(result) => {
                tm.set_pending(PendingTranslatePayload::Image { job_id, result });
                let _ = app_handle.emit("translate:pending", ());
            }
            Err(message) => {
                tm.set_pending(PendingTranslatePayload::ImageError { job_id, message });
                let _ = app_handle.emit("translate:pending", ());
            }
        }
    });

    Ok(())
}

/// Uses macOS native interactive `/usr/sbin/screencapture` for instant, zero-blur,
/// zero-RAM multi-monitor region/window capture.
#[cfg(target_os = "macos")]
pub fn capture_region_native_macos() -> Result<NativeCaptureOutcome, String> {
    use std::fs;
    use std::process::Command;
    use std::time::{SystemTime, UNIX_EPOCH};

    if NATIVE_CAPTURE_IN_PROGRESS
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return Ok(NativeCaptureOutcome::Cancelled);
    }

    struct CaptureGuard;
    impl Drop for CaptureGuard {
        fn drop(&mut self) {
            NATIVE_CAPTURE_IN_PROGRESS.store(false, Ordering::SeqCst);
        }
    }
    let _guard = CaptureGuard;

    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = std::env::temp_dir().join(format!(
        "pinclip_cap_{}_{nanos}.png",
        std::process::id()
    ));

    let status = Command::new("/usr/sbin/screencapture")
        .args(["-i", "-x", "-o", "-t", "png"])
        .arg(&tmp_path)
        .status()
        .map_err(|e| format!("无法调用系统截屏工具 screencapture: {e}"))?;

    if !status.success() || !tmp_path.exists() {
        let _ = fs::remove_file(&tmp_path);
        return Ok(NativeCaptureOutcome::Cancelled);
    }

    let png_bytes = fs::read(&tmp_path).map_err(|e| format!("读取截屏临时文件失败: {e}"))?;
    let _ = fs::remove_file(&tmp_path);

    if png_bytes.is_empty() {
        return Ok(NativeCaptureOutcome::Cancelled);
    }

    let dyn_img =
        image::load_from_memory(&png_bytes).map_err(|e| format!("解码截屏图片失败: {e}"))?;
    let rgba = dyn_img.to_rgba8();
    if rgba.width() < 4 || rgba.height() < 4 {
        return Err("选区太小，请重新框选包含文字的区域".to_string());
    }

    Ok(NativeCaptureOutcome::Captured(rgba, png_bytes))
}

#[allow(dead_code)]
fn pick_target_monitor(app: &AppHandle) -> Result<Monitor, String> {
    let monitors = Monitor::all().map_err(|e| format!("获取显示器列表失败: {e}"))?;
    if monitors.is_empty() {
        return Err("未检测到可用显示器".to_string());
    }

    if let Ok(cursor) = app.cursor_position() {
        for m in &monitors {
            let mx = m.x().unwrap_or(0) as f64;
            let my = m.y().unwrap_or(0) as f64;
            let mw = m.width().unwrap_or(0) as f64;
            let mh = m.height().unwrap_or(0) as f64;
            let in_direct =
                cursor.x >= mx && cursor.x < mx + mw && cursor.y >= my && cursor.y < my + mh;
            #[cfg(target_os = "macos")]
            let matched = {
                let scale = m.scale_factor().unwrap_or(1.0) as f64;
                let in_scaled = cursor.x >= mx * scale
                    && cursor.x < (mx + mw) * scale
                    && cursor.y >= my * scale
                    && cursor.y < (my + mh) * scale;
                in_direct || in_scaled
            };
            #[cfg(not(target_os = "macos"))]
            let matched = in_direct;
            if matched {
                return Ok(m.clone());
            }
        }
    }

    if let Some(primary) = monitors.iter().find(|m| m.is_primary().unwrap_or(false)) {
        return Ok(primary.clone());
    }

    Ok(monitors[0].clone())
}

#[allow(dead_code)]
fn encode_preview_jpeg(img: &RgbaImage, logical_w: u32, logical_h: u32) -> Result<Vec<u8>, String> {
    let rgb = if img.width() > logical_w && logical_w > 0 && logical_h > 0 {
        let resized = imageops::resize(img, logical_w, logical_h, imageops::FilterType::Nearest);
        DynamicImage::ImageRgba8(resized).to_rgb8()
    } else {
        DynamicImage::ImageRgba8(img.clone()).to_rgb8()
    };

    let mut buf = Vec::with_capacity(128 * 1024);
    let mut encoder = JpegEncoder::new_with_quality(&mut buf, 82);
    encoder
        .encode(rgb.as_raw(), rgb.width(), rgb.height(), ColorType::Rgb8.into())
        .map_err(|e| format!("编码预览 JPEG 失败: {e}"))?;
    Ok(buf)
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

#[allow(dead_code)]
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
