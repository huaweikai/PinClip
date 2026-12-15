use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent};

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
            .inner_size(520.0, 380.0)
            .resizable(true)
            .decorations(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .center()
            .build()?,
        "screenshot" => builder
            .title("PinClip 截图")
            .fullscreen(true)
            .resizable(false)
            .decorations(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .build()?,
        _ => builder
            .title("PinClip 设置")
            .inner_size(640.0, 460.0)
            .min_inner_size(520.0, 380.0)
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
