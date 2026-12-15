use std::borrow::Cow;
use std::collections::HashMap;
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use arboard::{Clipboard, ImageData};
use base64::Engine;
use chrono::Local;
use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager, WebviewWindowBuilder, WindowEvent};

use crate::modules::screenshot;
use crate::modules::translate::TranslateManager;
use crate::windows;

#[derive(Debug, Clone, Serialize)]
pub struct ImagePayload {
    pub data_url: String,
    pub width: u32,
    pub height: u32,
}

struct StoredImage {
    data_url: String,
    png_bytes: Vec<u8>,
    width: u32,
    height: u32,
}

pub struct PinManager {
    editor_image: Mutex<Option<ImagePayload>>,
    editor_png_bytes: Mutex<Option<Vec<u8>>>,
    pins: Mutex<HashMap<String, StoredImage>>,
    next_pin_id: AtomicU64,
}

impl PinManager {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            editor_image: Mutex::new(None),
            editor_png_bytes: Mutex::new(None),
            pins: Mutex::new(HashMap::new()),
            next_pin_id: AtomicU64::new(1),
        })
    }

    pub fn open_editor_with_png(
        &self,
        app: &AppHandle,
        png_bytes: &[u8],
        width: u32,
        height: u32,
    ) -> Result<(), String> {
        let encoded = base64::engine::general_purpose::STANDARD.encode(png_bytes);
        let data_url = format!("data:image/png;base64,{encoded}");

        {
            let mut guard = self
                .editor_image
                .lock()
                .map_err(|_| "Editor state lock poisoned")?;
            *guard = Some(ImagePayload {
                data_url,
                width,
                height,
            });
        }
        {
            let mut png_guard = self
                .editor_png_bytes
                .lock()
                .map_err(|_| "Editor PNG lock poisoned")?;
            *png_guard = Some(png_bytes.to_vec());
        }

        // Size the editor window comfortably around the captured image (accounting for Retina 2x).
        let scale_guess = if width > 1600 || height > 1000 { 2.0 } else { 1.0 };
        let logical_w = ((width as f64 / scale_guess) + 64.0).clamp(620.0, 1180.0);
        let logical_h = ((height as f64 / scale_guess) + 128.0).clamp(420.0, 820.0);

        windows::show_editor_window(app, logical_w, logical_h).map_err(|e| e.to_string())?;
        let _ = app.emit("editor:ready", ());
        Ok(())
    }

    pub fn get_editor_image(&self) -> Result<Option<ImagePayload>, String> {
        let guard = self
            .editor_image
            .lock()
            .map_err(|_| "Editor state lock poisoned")?;
        Ok(guard.clone())
    }

    pub fn get_editor_png_bytes(&self) -> Result<Vec<u8>, String> {
        let guard = self
            .editor_png_bytes
            .lock()
            .map_err(|_| "Editor PNG lock poisoned")?;
        guard
            .clone()
            .ok_or_else(|| "当前没有待识别的截图缓存".to_string())
    }

    pub fn clear_editor_image(&self) {
        if let Ok(mut guard) = self.editor_image.lock() {
            *guard = None;
        }
        if let Ok(mut guard) = self.editor_png_bytes.lock() {
            *guard = None;
        }
    }

    pub fn close_editor(&self, app: &AppHandle) {
        self.clear_editor_image();
        windows::destroy_window_async(app, "editor");
    }

    pub fn create_pin(
        self: &Arc<Self>,
        app: &AppHandle,
        png_base64: &str,
        display_width: Option<f64>,
        display_height: Option<f64>,
    ) -> Result<String, String> {
        let (png_bytes, rgba) = decode_png_base64(png_base64)?;
        let width = rgba.width();
        let height = rgba.height();
        let data_url = format!(
            "data:image/png;base64,{}",
            base64::engine::general_purpose::STANDARD.encode(&png_bytes)
        );

        let id = self.next_pin_id.fetch_add(1, Ordering::SeqCst);
        let label = format!("pin-{id}");

        {
            let mut pins = self.pins.lock().map_err(|_| "Pin map lock poisoned")?;
            pins.insert(
                label.clone(),
                StoredImage {
                    data_url,
                    png_bytes,
                    width,
                    height,
                },
            );
        }

        // Compute crisp initial window dimensions preserving image aspect ratio.
        let scale_guess = if width > 1400 || height > 900 { 2.0 } else { 1.0 };
        let mut win_w = display_width.unwrap_or(width as f64 / scale_guess);
        let mut win_h = display_height.unwrap_or(height as f64 / scale_guess);
        let max_w = 900.0;
        let max_h = 700.0;
        if win_w > max_w || win_h > max_h {
            let ratio = (max_w / win_w).min(max_h / win_h);
            win_w *= ratio;
            win_h *= ratio;
        }
        win_w = win_w.max(120.0);
        win_h = win_h.max(80.0);

        let window = WebviewWindowBuilder::new(app, &label, windows::app_webview_url())
            .title("PinClip 贴图")
            .inner_size(win_w, win_h)
            .min_inner_size(80.0, 60.0)
            .decorations(false)
            .transparent(true)
            .always_on_top(true)
            .skip_taskbar(true)
            .resizable(true)
            .center()
            .build()
            .map_err(|e| {
                if let Ok(mut pins) = self.pins.lock() {
                    pins.remove(&label);
                }
                format!("创建置顶贴图窗口失败: {e}")
            })?;

        crate::windows::apply_rounded_frameless_style(&window, 6.0);

        // Free image bytes immediately when the pin window is closed.
        let mgr = Arc::clone(self);
        let label_for_drop = label.clone();
        window.on_window_event(move |event| {
            if let WindowEvent::Destroyed = event {
                if let Ok(mut pins) = mgr.pins.lock() {
                    pins.remove(&label_for_drop);
                }
            }
        });

        self.close_editor(app);
        let _ = window.set_focus();
        Ok(label)
    }

    pub fn get_pin_data(&self, label: &str) -> Result<Option<ImagePayload>, String> {
        let pins = self.pins.lock().map_err(|_| "Pin map lock poisoned")?;
        Ok(pins.get(label).map(|entry| ImagePayload {
            data_url: entry.data_url.clone(),
            width: entry.width,
            height: entry.height,
        }))
    }

    pub fn get_pin_png_bytes(&self, label: &str) -> Result<Vec<u8>, String> {
        let pins = self.pins.lock().map_err(|_| "Pin map lock poisoned")?;
        pins.get(label)
            .map(|entry| entry.png_bytes.clone())
            .ok_or_else(|| "未找到贴图缓存".to_string())
    }

    pub fn copy_pin(&self, label: &str) -> Result<(), String> {
        let png_bytes = {
            let pins = self.pins.lock().map_err(|_| "Pin map lock poisoned")?;
            pins.get(label)
                .map(|e| e.png_bytes.clone())
                .ok_or_else(|| "贴图数据不存在".to_string())?
        };
        write_png_bytes_to_clipboard(&png_bytes)
    }

    pub fn translate_pin(
        &self,
        app: &AppHandle,
        translate_manager: &Arc<TranslateManager>,
        label: &str,
    ) -> Result<(), String> {
        let png_bytes = {
            let pins = self.pins.lock().map_err(|_| "Pin map lock poisoned")?;
            pins.get(label)
                .map(|e| e.png_bytes.clone())
                .ok_or_else(|| "贴图数据不存在".to_string())?
        };
        let rgba = image::load_from_memory(&png_bytes)
            .map_err(|e| format!("解码贴图失败: {e}"))?
            .to_rgba8();
        screenshot::dispatch_image_translate(app, translate_manager, rgba, png_bytes, None, None)
    }
}

pub fn copy_png_base64_to_clipboard(png_base64: &str) -> Result<(), String> {
    let (png_bytes, _) = decode_png_base64(png_base64)?;
    write_png_bytes_to_clipboard(&png_bytes)
}

pub fn save_png_base64_to_desktop(app: &AppHandle, png_base64: &str) -> Result<String, String> {
    let (png_bytes, _) = decode_png_base64(png_base64)?;
    let target_dir = app
        .path()
        .desktop_dir()
        .or_else(|_| app.path().picture_dir())
        .or_else(|_| app.path().download_dir())
        .map_err(|e| format!("无法获取保存目录: {e}"))?;

    fs::create_dir_all(&target_dir).map_err(|e| format!("创建保存目录失败: {e}"))?;
    let base_name = format!("PinClip_{}", Local::now().format("%Y%m%d_%H%M%S"));
    let mut full_path = target_dir.join(format!("{base_name}.png"));
    if full_path.exists() {
        full_path = target_dir.join(format!(
            "PinClip_{}.png",
            Local::now().format("%Y%m%d_%H%M%S_%3f")
        ));
    }
    fs::write(&full_path, &png_bytes).map_err(|e| format!("写入 PNG 文件失败: {e}"))?;
    Ok(full_path.to_string_lossy().to_string())
}

pub fn decode_png_base64(input: &str) -> Result<(Vec<u8>, image::RgbaImage), String> {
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

fn write_png_bytes_to_clipboard(png_bytes: &[u8]) -> Result<(), String> {
    let rgba = image::load_from_memory(png_bytes)
        .map_err(|e| format!("解码 PNG 失败: {e}"))?
        .to_rgba8();
    let (w, h) = rgba.dimensions();
    let mut cb = Clipboard::new().map_err(|e| format!("访问系统剪贴板失败: {e}"))?;
    cb.set_image(ImageData {
        width: w as usize,
        height: h as usize,
        bytes: Cow::Owned(rgba.into_raw()),
    })
    .map_err(|e| format!("写入图片到剪贴板失败: {e}"))?;
    Ok(())
}
