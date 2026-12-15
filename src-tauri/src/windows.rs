use tauri::{
    AppHandle, Emitter, LogicalSize, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder,
    WindowEvent,
};

use crate::modules::clipboard::paste;

fn create_window(app: &AppHandle, label: &str) -> tauri::Result<WebviewWindow> {
    let builder = WebviewWindowBuilder::new(app, label, WebviewUrl::App("index.html".into()));

    let window = match label {
        "clipboard" => builder
            .title("PinClip 剪贴板")
            .inner_size(480.0, 540.0)
            .resizable(false)
            .decorations(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .center()
            .build()?,
        "translate" => builder
            .title("PinClip 翻译")
            .inner_size(640.0, 520.0)
            .min_inner_size(460.0, 360.0)
            .resizable(true)
            .decorations(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .center()
            .build()?,
        "screenshot" => builder
            .title("PinClip 截图")
            .resizable(false)
            .decorations(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .visible(false)
            .build()?,
        "editor" => builder
            .title("PinClip 截图标注")
            .inner_size(840.0, 580.0)
            .min_inner_size(560.0, 380.0)
            .resizable(true)
            .decorations(false)
            .always_on_top(true)
            .center()
            .build()?,
        _ => builder
            .title("PinClip 设置")
            .inner_size(680.0, 580.0)
            .min_inner_size(540.0, 440.0)
            .resizable(true)
            .center()
            .build()?,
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
