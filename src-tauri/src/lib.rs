mod modules;
mod shortcuts;
mod tray;
mod windows;

use std::sync::Arc;

use modules::clipboard::{listener, paste, ClipItem, ClipQuery, ClipboardManager, PasteResult};
use modules::translate::{builtin_plugins, TranslatorPluginMeta};
use shortcuts::ShortcutConfig;
use tauri::{AppHandle, Manager, State};
use tauri_plugin_global_shortcut::ShortcutState;

#[tauri::command]
fn get_shortcuts() -> ShortcutConfig {
    ShortcutConfig::default()
}

#[tauri::command]
fn list_translator_plugins() -> Vec<TranslatorPluginMeta> {
    builtin_plugins()
}

#[tauri::command]
fn open_window(app: AppHandle, label: String) -> Result<(), String> {
    match label.as_str() {
        "clipboard" | "translate" | "screenshot" => {
            windows::toggle_window(&app, &label).map_err(|e| e.to_string())
        }
        "settings" => windows::show_window(&app, "settings").map_err(|e| e.to_string()),
        _ => Err(format!("Unsupported window label: {label}")),
    }
}

#[tauri::command]
fn clipboard_list(
    manager: State<'_, Arc<ClipboardManager>>,
    query: Option<ClipQuery>,
) -> Result<Vec<ClipItem>, String> {
    manager.list(&query.unwrap_or_default())
}

#[tauri::command]
fn clipboard_copy_item(
    app: AppHandle,
    manager: State<'_, Arc<ClipboardManager>>,
    id: i64,
    auto_paste: Option<bool>,
) -> Result<PasteResult, String> {
    manager.copy_item(&app, id, auto_paste.unwrap_or(true))
}

#[tauri::command]
fn clipboard_check_accessibility(prompt: Option<bool>) -> bool {
    paste::check_accessibility(prompt.unwrap_or(false))
}

#[tauri::command]
fn clipboard_hide(app: AppHandle) {
    if let Some(win) = app.get_webview_window("clipboard") {
        let _ = win.hide();
    }
    paste::restore_previous_app();
}

#[tauri::command]
fn clipboard_toggle_pin(
    app: AppHandle,
    manager: State<'_, Arc<ClipboardManager>>,
    id: i64,
) -> Result<bool, String> {
    manager.toggle_pin(&app, id)
}

#[tauri::command]
fn clipboard_delete(
    app: AppHandle,
    manager: State<'_, Arc<ClipboardManager>>,
    id: i64,
) -> Result<(), String> {
    manager.delete(&app, id)
}

#[tauri::command]
fn clipboard_clear_unpinned(
    app: AppHandle,
    manager: State<'_, Arc<ClipboardManager>>,
) -> Result<(), String> {
    manager.clear_unpinned(&app)
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app = tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, shortcut, event| {
                    if event.state() == ShortcutState::Pressed {
                        shortcuts::handle_shortcut(app, shortcut);
                    }
                })
                .build(),
        )
        .invoke_handler(tauri::generate_handler![
            get_shortcuts,
            list_translator_plugins,
            open_window,
            clipboard_list,
            clipboard_copy_item,
            clipboard_check_accessibility,
            clipboard_hide,
            clipboard_toggle_pin,
            clipboard_delete,
            clipboard_clear_unpinned
        ])
        .setup(|app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            let data_dir = app
                .path()
                .app_data_dir()
                .map_err(|e| format!("Failed to resolve app data dir: {e}"))?;
            let clipboard_manager = ClipboardManager::new(&data_dir)?;
            app.manage(clipboard_manager.clone());
            listener::spawn_listener(app.handle().clone(), clipboard_manager);

            tray::setup_tray(app.handle())?;
            shortcuts::register_default_shortcuts(app.handle());

            if cfg!(debug_assertions) {
                let _ = windows::show_window(app.handle(), "settings");
            }

            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building PinClip");

    app.run(|_app_handle, event| {
        if let tauri::RunEvent::ExitRequested { api, code, .. } = event {
            if code.is_none() {
                api.prevent_exit();
            }
        }
    });
}
