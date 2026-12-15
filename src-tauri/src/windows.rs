use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use tauri::{
    AppHandle, Emitter, LogicalSize, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder,
    WindowEvent,
};

use crate::modules::app_settings::AppSettingsManager;
use crate::modules::clipboard::paste;
use crate::modules::pin::PinManager;
use crate::modules::translate::TranslateManager;
use crate::shortcuts::ShortcutManager;

/// Destroy the hidden clipboard WebView after 2 minutes of inactivity so idle RAM stays minimal
/// while rapid repeated Option+V usage remains 0ms instant.
const CLIPBOARD_IDLE_DESTROY_SECS: u64 = 120;
static CLIPBOARD_HIDE_GEN: AtomicU64 = AtomicU64::new(0);

fn cancel_clipboard_idle_destroy() {
    CLIPBOARD_HIDE_GEN.fetch_add(1, Ordering::SeqCst);
}

pub fn destroy_window_async(app: &AppHandle, label: &str) {
    if let Some(win) = app.get_webview_window(label) {
        let _ = win.hide();
    }
    let app_handle = app.clone();
    let label_owned = label.to_string();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(Duration::from_millis(25)).await;
        if let Some(win) = app_handle.get_webview_window(&label_owned) {
            if !win.is_visible().unwrap_or(false) {
                let _ = win.destroy();
            }
        }
    });
}

pub fn hide_clipboard(app: &AppHandle) {
    if let Some(win) = app.get_webview_window("clipboard") {
        let _ = win.hide();
    }

    let gen = CLIPBOARD_HIDE_GEN.fetch_add(1, Ordering::SeqCst) + 1;
    let app_handle = app.clone();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(Duration::from_secs(CLIPBOARD_IDLE_DESTROY_SECS)).await;
        if CLIPBOARD_HIDE_GEN.load(Ordering::SeqCst) != gen {
            return;
        }
        if let Some(win) = app_handle.get_webview_window("clipboard") {
            if !win.is_visible().unwrap_or(false) {
                let _ = win.destroy();
            }
        }
    });
}

pub(crate) fn app_webview_url() -> WebviewUrl {
    #[cfg(all(target_os = "macos", not(debug_assertions)))]
    {
        WebviewUrl::CustomProtocol(
            "pinclip://app/index.html"
                .parse()
                .expect("valid pinclip protocol URL"),
        )
    }
    #[cfg(not(all(target_os = "macos", not(debug_assertions))))]
    {
        WebviewUrl::App("index.html".into())
    }
}

fn create_window(app: &AppHandle, label: &str) -> tauri::Result<WebviewWindow> {
    let preferred_theme = app
        .try_state::<Arc<AppSettingsManager>>()
        .and_then(|m| m.tauri_theme());

    let mut builder = WebviewWindowBuilder::new(app, label, app_webview_url());
    if let Some(theme) = preferred_theme {
        builder = builder.theme(Some(theme));
    }

    let window = match label {
        "clipboard" => {
            let win = builder
                .title("PinClip 剪贴板")
                .inner_size(480.0, 540.0)
                .resizable(false)
                .decorations(false)
                .transparent(true)
                .always_on_top(true)
                .skip_taskbar(true)
                .center()
                .build()?;
            apply_rounded_frameless_style(&win, 12.0);
            win
        }
        "translate" => {
            let win = builder
                .title("PinClip 翻译")
                .inner_size(640.0, 520.0)
                .min_inner_size(460.0, 360.0)
                .resizable(true)
                .decorations(false)
                .transparent(true)
                .always_on_top(true)
                .skip_taskbar(true)
                .center()
                .build()?;
            apply_rounded_frameless_style(&win, 12.0);
            win
        }
        "screenshot" => builder
            .title("PinClip 截图")
            .resizable(false)
            .decorations(false)
            .shadow(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .visible(false)
            .build()?,
        "editor" => {
            let win = builder
                .title("PinClip 截图标注")
                .inner_size(840.0, 580.0)
                .min_inner_size(560.0, 380.0)
                .resizable(true)
                .decorations(false)
                .transparent(true)
                .always_on_top(true)
                .center()
                .build()?;
            apply_rounded_frameless_style(&win, 12.0);
            win
        }
        _ => {
            #[cfg(target_os = "macos")]
            let builder = builder
                .title_bar_style(tauri::TitleBarStyle::Overlay)
                .hidden_title(true);

            let win = builder
                .title("PinClip")
                .inner_size(700.0, 620.0)
                .min_inner_size(560.0, 460.0)
                .resizable(true)
                .center()
                .build()?;

            #[cfg(target_os = "macos")]
            if let Ok(ns_win) = win.ns_window() {
                extern "C" {
                    fn pinclip_configure_unified_titlebar(ns_window: *mut std::ffi::c_void);
                }
                unsafe {
                    pinclip_configure_unified_titlebar(ns_win);
                }
            }

            win
        }
    };

    // Hybrid memory lifecycle:
    // - `clipboard`: hide immediately for instant Option+V reopening, auto-destroy after 2 min idle.
    // - `settings` / `translate` / `editor` / `screenshot`: destroy immediately on close to reclaim WebView RAM.
    let app_clone = app.clone();
    let label_owned = label.to_string();
    window.on_window_event(move |event| match event {
        WindowEvent::CloseRequested { api, .. } => match label_owned.as_str() {
            "clipboard" => {
                api.prevent_close();
                hide_clipboard(&app_clone);
            }
            "translate" => {
                if let Some(tm) = app_clone.try_state::<Arc<TranslateManager>>() {
                    tm.cancel_pending();
                }
            }
            "editor" => {
                if let Some(pm) = app_clone.try_state::<Arc<PinManager>>() {
                    pm.clear_editor_image();
                }
            }
            "settings" => {
                if let Some(sm) = app_clone.try_state::<Arc<ShortcutManager>>() {
                    sm.resume_if_paused(&app_clone);
                }
            }
            _ => {}
        },
        WindowEvent::Destroyed if label_owned == "settings" => {
            if let Some(sm) = app_clone.try_state::<Arc<ShortcutManager>>() {
                sm.resume_if_paused(&app_clone);
            }
        }
        WindowEvent::Focused(false) if label_owned == "clipboard" => {
            hide_clipboard(&app_clone);
        }
        _ => {}
    });

    Ok(window)
}

pub(crate) fn apply_rounded_frameless_style(win: &WebviewWindow, radius: f64) {
    #[cfg(target_os = "macos")]
    {
        if let Ok(ns_win) = win.ns_window() {
            extern "C" {
                fn pinclip_configure_rounded_frameless_window(
                    ns_window: *mut std::ffi::c_void,
                    radius: f64,
                );
            }
            unsafe {
                pinclip_configure_rounded_frameless_window(ns_win, radius);
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (win, radius);
    }
}

#[allow(dead_code)]
pub fn ensure_screenshot_window(app: &AppHandle) -> tauri::Result<WebviewWindow> {
    match app.get_webview_window("screenshot") {
        Some(win) => Ok(win),
        None => create_window(app, "screenshot"),
    }
}

pub fn show_editor_window(app: &AppHandle, width: f64, height: f64) -> tauri::Result<()> {
    let window = match app.get_webview_window("editor") {
        Some(win) => win,
        None => create_window(app, "editor")?,
    };

    let _ = window.unminimize();
    let _ = window.set_size(LogicalSize::new(width, height));
    let _ = window.center();
    window.show()?;
    window.set_focus()?;
    Ok(())
}

pub fn show_window(app: &AppHandle, label: &str) -> tauri::Result<()> {
    if label == "clipboard" {
        cancel_clipboard_idle_destroy();
        paste::capture_frontmost_app();
    }

    let window = match app.get_webview_window(label) {
        Some(win) => win,
        None => create_window(app, label)?,
    };

    let _ = window.unminimize();
    window.show()?;
    window.set_focus()?;

    if label == "clipboard" {
        let _ = window.emit("clipboard:opened", ());
    }
    Ok(())
}

pub fn toggle_window(app: &AppHandle, label: &str) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window(label) {
        if window.is_visible().unwrap_or(false) {
            if label == "clipboard" {
                hide_clipboard(app);
                paste::restore_previous_app();
            } else {
                if label == "translate" {
                    if let Some(tm) = app.try_state::<Arc<TranslateManager>>() {
                        tm.cancel_pending();
                    }
                }
                destroy_window_async(app, label);
            }
            return Ok(());
        }
        if label == "clipboard" {
            cancel_clipboard_idle_destroy();
            paste::capture_frontmost_app();
        }
        let _ = window.unminimize();
        window.show()?;
        window.set_focus()?;
        if label == "clipboard" {
            let _ = window.emit("clipboard:opened", ());
        }
        return Ok(());
    }

    show_window(app, label)
}
