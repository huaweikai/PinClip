use std::sync::Arc;

use tauri::{
    AppHandle, Emitter, LogicalSize, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder,
    WindowEvent,
};

use crate::modules::app_settings::AppSettingsManager;
use crate::modules::clipboard::paste;

fn create_window(app: &AppHandle, label: &str) -> tauri::Result<WebviewWindow> {
    let preferred_theme = app
        .try_state::<Arc<AppSettingsManager>>()
        .and_then(|m| m.tauri_theme());

    let mut builder = WebviewWindowBuilder::new(app, label, WebviewUrl::App("index.html".into()));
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

    // Hide reusable panels instead of destroying them so reopening stays instant.
    let win_clone = window.clone();
    let is_clipboard = label == "clipboard";
    window.on_window_event(move |event| match event {
        WindowEvent::CloseRequested { api, .. } => {
            api.prevent_close();
            let _ = win_clone.hide();
        }
        WindowEvent::Focused(false) if is_clipboard => {
            let _ = win_clone.hide();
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
            window.hide()?;
            if label == "clipboard" {
                paste::restore_previous_app();
            }
            return Ok(());
        }
        if label == "clipboard" {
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
