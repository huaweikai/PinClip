mod modules;
mod shortcuts;
mod tray;
mod windows;

use std::sync::Arc;

use modules::clipboard::{listener, paste, ClipItem, ClipQuery, ClipboardManager, PasteResult};
use modules::pin::{self, ImagePayload, PinManager};
use modules::screenshot::{self, CropRect, PendingCapturePayload, ScreenshotManager};
use modules::translate::{
    PendingTranslatePayload, TranslateManager, TranslateRequest, TranslateResponse,
    TranslateSettings, TranslatedBlock, TranslatorPluginMeta,
};
use shortcuts::ShortcutConfig;
use tauri::{AppHandle, Emitter, Manager, State};
use tauri_plugin_global_shortcut::ShortcutState;

#[tauri::command]
fn get_shortcuts() -> ShortcutConfig {
    ShortcutConfig::default()
}

#[tauri::command]
fn list_translator_plugins(
    manager: State<'_, Arc<TranslateManager>>,
) -> Vec<TranslatorPluginMeta> {
    manager.list_plugins()
}

#[tauri::command]
fn open_window(app: AppHandle, label: String) -> Result<(), String> {
    match label.as_str() {
        "clipboard" | "translate" => {
            windows::toggle_window(&app, &label).map_err(|e| e.to_string())
        }
        "screenshot" => {
            shortcuts::trigger_screenshot_annotate(&app);
            Ok(())
        }
        "screenshot_translate" => {
            shortcuts::trigger_screenshot_translate(&app);
            Ok(())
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

#[tauri::command]
fn translate_get_settings(manager: State<'_, Arc<TranslateManager>>) -> TranslateSettings {
    manager.get_settings()
}

#[tauri::command]
fn translate_save_settings(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    settings: TranslateSettings,
) -> Result<TranslateSettings, String> {
    let saved = manager.save_settings(settings)?;
    let _ = app.emit("translate:settings-changed", ());
    Ok(saved)
}

#[tauri::command]
async fn translate_text(
    manager: State<'_, Arc<TranslateManager>>,
    request: TranslateRequest,
) -> Result<TranslateResponse, String> {
    manager.translate(request).await
}

#[tauri::command]
async fn translate_test_provider(
    manager: State<'_, Arc<TranslateManager>>,
    provider_id: String,
) -> Result<TranslateResponse, String> {
    manager.test_provider(&provider_id).await
}

#[tauri::command]
fn translate_take_pending(
    manager: State<'_, Arc<TranslateManager>>,
) -> Option<PendingTranslatePayload> {
    manager.take_pending()
}

#[tauri::command]
fn translate_open_with_text(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    text: String,
) -> Result<(), String> {
    manager.set_pending(PendingTranslatePayload::Text { text });
    windows::show_window(&app, "translate").map_err(|e| e.to_string())?;
    let _ = app.emit("translate:pending", ());
    Ok(())
}

#[tauri::command]
fn screenshot_start_capture(
    app: AppHandle,
    mode: Option<String>,
) -> Result<(), String> {
    let mode_str = mode.unwrap_or_else(|| "translate".to_string());
    if mode_str == "translate" {
        shortcuts::trigger_screenshot_translate(&app);
    } else {
        shortcuts::trigger_screenshot_annotate(&app);
    }
    Ok(())
}

#[tauri::command]
fn screenshot_crop_to_editor(
    app: AppHandle,
    screenshot_manager: State<'_, Arc<ScreenshotManager>>,
    pin_manager: State<'_, Arc<PinManager>>,
    rect: CropRect,
) -> Result<(), String> {
    let (cropped_img, png_bytes) = screenshot_manager.take_cropped(&rect)?;

    if let Some(win) = app.get_webview_window("screenshot") {
        let _ = win.hide();
    }

    pin_manager.open_editor_with_png(&app, &png_bytes, cropped_img.width(), cropped_img.height())
}

#[tauri::command]
fn editor_get_pending(manager: State<'_, Arc<PinManager>>) -> Result<Option<ImagePayload>, String> {
    manager.get_editor_image()
}

#[tauri::command]
fn editor_close(app: AppHandle, manager: State<'_, Arc<PinManager>>) {
    manager.close_editor(&app);
}

#[tauri::command]
fn editor_copy_png(
    app: AppHandle,
    manager: State<'_, Arc<PinManager>>,
    png_base64: String,
) -> Result<(), String> {
    pin::copy_png_base64_to_clipboard(&png_base64)?;
    manager.close_editor(&app);
    Ok(())
}

#[tauri::command]
fn editor_save_png(app: AppHandle, png_base64: String) -> Result<String, String> {
    pin::save_png_base64_to_desktop(&app, &png_base64)
}

#[tauri::command]
fn editor_pin_png(
    app: AppHandle,
    manager: State<'_, Arc<PinManager>>,
    png_base64: String,
    display_width: Option<f64>,
    display_height: Option<f64>,
) -> Result<String, String> {
    manager
        .inner()
        .create_pin(&app, &png_base64, display_width, display_height)
}

#[tauri::command]
fn editor_translate_png(
    app: AppHandle,
    pin_manager: State<'_, Arc<PinManager>>,
    translate_manager: State<'_, Arc<TranslateManager>>,
    png_base64: String,
) -> Result<(), String> {
    let (png_bytes, rgba) = pin::decode_png_base64(&png_base64)?;
    pin_manager.close_editor(&app);
    screenshot::dispatch_image_translate(
        &app,
        translate_manager.inner(),
        rgba,
        png_bytes,
        None,
        None,
    )
}

#[tauri::command]
fn pin_get_data(
    manager: State<'_, Arc<PinManager>>,
    label: String,
) -> Result<Option<ImagePayload>, String> {
    manager.get_pin_data(&label)
}

#[tauri::command]
fn pin_copy(manager: State<'_, Arc<PinManager>>, label: String) -> Result<(), String> {
    manager.copy_pin(&label)
}

#[tauri::command]
fn pin_translate(
    app: AppHandle,
    pin_manager: State<'_, Arc<PinManager>>,
    translate_manager: State<'_, Arc<TranslateManager>>,
    label: String,
) -> Result<(), String> {
    pin_manager.translate_pin(&app, translate_manager.inner(), &label)
}

#[tauri::command]
fn screenshot_get_pending(
    manager: State<'_, Arc<ScreenshotManager>>,
) -> Result<Option<PendingCapturePayload>, String> {
    manager.get_pending()
}

#[tauri::command]
fn screenshot_cancel(app: AppHandle, manager: State<'_, Arc<ScreenshotManager>>) {
    manager.cancel(&app);
}

#[tauri::command]
async fn translate_retranslate_blocks(
    manager: State<'_, Arc<TranslateManager>>,
    blocks: Vec<TranslatedBlock>,
    provider_id: Option<String>,
    target_lang: Option<String>,
) -> Result<(Vec<TranslatedBlock>, String, Option<String>, String), String> {
    manager
        .retranslate_blocks(blocks, provider_id, target_lang)
        .await
}

#[tauri::command]
fn screenshot_crop_and_translate(
    app: AppHandle,
    screenshot_manager: State<'_, Arc<ScreenshotManager>>,
    translate_manager: State<'_, Arc<TranslateManager>>,
    rect: CropRect,
    provider_id: Option<String>,
    target_lang: Option<String>,
) -> Result<(), String> {
    let (cropped_img, png_bytes) = screenshot_manager.take_cropped(&rect)?;

    if let Some(win) = app.get_webview_window("screenshot") {
        let _ = win.hide();
    }

    screenshot::dispatch_image_translate(
        &app,
        translate_manager.inner(),
        cropped_img,
        png_bytes,
        provider_id,
        target_lang,
    )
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
            clipboard_clear_unpinned,
            translate_get_settings,
            translate_save_settings,
            translate_text,
            translate_retranslate_blocks,
            translate_test_provider,
            translate_take_pending,
            translate_open_with_text,
            screenshot_start_capture,
            screenshot_get_pending,
            screenshot_cancel,
            screenshot_crop_and_translate,
            screenshot_crop_to_editor,
            editor_get_pending,
            editor_close,
            editor_copy_png,
            editor_save_png,
            editor_pin_png,
            editor_translate_png,
            pin_get_data,
            pin_copy,
            pin_translate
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

            let translate_manager = TranslateManager::new(&data_dir)?;
            app.manage(translate_manager);

            let screenshot_manager = ScreenshotManager::new();
            app.manage(screenshot_manager);

            let pin_manager = PinManager::new();
            app.manage(pin_manager);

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
