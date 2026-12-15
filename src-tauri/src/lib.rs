mod modules;
mod shortcuts;
mod tray;
mod windows;

use modules::translate::{builtin_plugins, TranslatorPluginMeta};
use shortcuts::ShortcutConfig;
use tauri::AppHandle;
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
            open_window
        ])
        .setup(|app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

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
