use std::sync::Arc;
use std::thread;

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager};
use tauri_plugin_global_shortcut::{Code, GlobalShortcutExt, Modifiers, Shortcut};

use crate::modules::clipboard::{paste, ClipboardManager};
use crate::modules::pin::PinManager;
use crate::modules::screenshot;
#[cfg(not(target_os = "macos"))]
use crate::modules::screenshot::ScreenshotManager;
use crate::modules::translate::{PendingTranslatePayload, TranslateManager};
use crate::windows;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShortcutConfig {
    pub clipboard: String,
    pub screenshot: String,
    pub translate: String,
    pub screenshot_translate: String,
}

impl Default for ShortcutConfig {
    fn default() -> Self {
        Self {
            clipboard: "Alt+V".to_string(),
            screenshot: "Alt+A".to_string(),
            translate: "Alt+T".to_string(),
            screenshot_translate: "Alt+S".to_string(),
        }
    }
}

pub fn clipboard_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyV)
}

pub fn screenshot_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyA)
}

pub fn translate_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyT)
}

pub fn screenshot_translate_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyS)
}

pub fn register_default_shortcuts(app: &AppHandle) {
    let shortcuts = [
        ("clipboard", clipboard_shortcut()),
        ("screenshot", screenshot_shortcut()),
        ("translate", translate_shortcut()),
        ("screenshot_translate", screenshot_translate_shortcut()),
    ];

    for (name, shortcut) in shortcuts {
        if let Err(err) = app.global_shortcut().register(shortcut) {
            eprintln!("[PinClip] Failed to register {name} shortcut ({shortcut}): {err}");
        }
    }
}

pub fn trigger_selection_translate(app: &AppHandle) {
    let app_handle = app.clone();
    thread::spawn(move || {
        let selected = app_handle
            .try_state::<Arc<ClipboardManager>>()
            .and_then(|cb| paste::capture_selected_text(&cb));

        if let Some(text) = selected {
            if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                tm.set_pending(PendingTranslatePayload::Text { text });
            }
            let _ = windows::show_window(&app_handle, "translate");
            let _ = app_handle.emit("translate:pending", ());
        } else {
            let _ = windows::show_window(&app_handle, "translate");
        }
    });
}

pub fn trigger_screenshot_translate(app: &AppHandle) {
    let app_handle = app.clone();
    thread::spawn(move || {
        // Hide translate window briefly if open so it doesn't obstruct the target area.
        if let Some(win) = app_handle.get_webview_window("translate") {
            if win.is_visible().unwrap_or(false) {
                let _ = win.hide();
                thread::sleep(std::time::Duration::from_millis(50));
            }
        }

        #[cfg(target_os = "macos")]
        {
            match screenshot::capture_region_native_macos() {
                Ok(screenshot::NativeCaptureOutcome::Captured(rgba, png_bytes)) => {
                    if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                        if let Err(err) = screenshot::dispatch_image_translate(
                            &app_handle,
                            &tm,
                            rgba,
                            png_bytes,
                            None,
                            None,
                        ) {
                            tm.set_pending(PendingTranslatePayload::Error { message: err });
                            let _ = windows::show_window(&app_handle, "translate");
                            let _ = app_handle.emit("translate:pending", ());
                        }
                    }
                }
                Ok(screenshot::NativeCaptureOutcome::Cancelled) => {}
                Err(err) => {
                    if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                        tm.set_pending(PendingTranslatePayload::Error { message: err });
                    }
                    let _ = windows::show_window(&app_handle, "translate");
                    let _ = app_handle.emit("translate:pending", ());
                }
            }
        }

        #[cfg(not(target_os = "macos"))]
        {
            let Some(sm) = app_handle.try_state::<Arc<ScreenshotManager>>() else {
                return;
            };
            if let Err(err) = sm.start_capture(&app_handle, "translate") {
                if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                    tm.set_pending(PendingTranslatePayload::Error { message: err });
                }
                let _ = windows::show_window(&app_handle, "translate");
                let _ = app_handle.emit("translate:pending", ());
            }
        }
    });
}

pub fn trigger_screenshot_annotate(app: &AppHandle) {
    let app_handle = app.clone();
    thread::spawn(move || {
        if let Some(win) = app_handle.get_webview_window("editor") {
            if win.is_visible().unwrap_or(false) {
                let _ = win.hide();
                thread::sleep(std::time::Duration::from_millis(50));
            }
        }

        #[cfg(target_os = "macos")]
        {
            match screenshot::capture_region_native_macos() {
                Ok(screenshot::NativeCaptureOutcome::Captured(rgba, png_bytes)) => {
                    if let Some(pm) = app_handle.try_state::<Arc<PinManager>>() {
                        if let Err(err) =
                            pm.open_editor_with_png(&app_handle, &png_bytes, rgba.width(), rgba.height())
                        {
                            eprintln!("[PinClip] Failed to open screenshot editor: {err}");
                        }
                    }
                }
                Ok(screenshot::NativeCaptureOutcome::Cancelled) => {}
                Err(err) => {
                    eprintln!("[PinClip] Native screenshot failed: {err}");
                }
            }
        }

        #[cfg(not(target_os = "macos"))]
        {
            if let Some(sm) = app_handle.try_state::<Arc<ScreenshotManager>>() {
                if let Err(err) = sm.start_capture(&app_handle, "annotate") {
                    eprintln!("[PinClip] Screenshot capture failed: {err}");
                }
            }
        }
    });
}

pub fn handle_shortcut(app: &AppHandle, shortcut: &Shortcut) {
    if *shortcut == clipboard_shortcut() {
        if let Err(err) = windows::toggle_window(app, "clipboard") {
            eprintln!("[PinClip] Clipboard shortcut failed: {err}");
        }
    } else if *shortcut == screenshot_shortcut() {
        trigger_screenshot_annotate(app);
    } else if *shortcut == translate_shortcut() {
        trigger_selection_translate(app);
    } else if *shortcut == screenshot_translate_shortcut() {
        trigger_screenshot_translate(app);
    }
}
