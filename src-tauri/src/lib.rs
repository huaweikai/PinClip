mod modules;
mod shortcuts;
mod tray;
mod windows;

use std::collections::HashMap;
use std::sync::Arc;

use modules::app_settings::{AppSettingsManager, ClipboardSettings};
use modules::clipboard::{listener, paste, ClipItem, ClipQuery, ClipboardManager, PasteResult};
use modules::pin::{self, ImagePayload, PinManager};
use modules::screenshot::{self, CropRect, PendingCapturePayload, ScreenshotManager};
use modules::translate::ocr::{self, OcrBlock};
use modules::translate::{
    PendingTranslatePayload, TranslateManager, TranslateRequest, TranslateResponse,
    TranslatedBlock, TranslatorPluginView,
};
use serde::Serialize;
use shortcuts::{ShortcutConfig, ShortcutManager};
use tauri::{AppHandle, Emitter, Manager, State};
use tauri_plugin_autostart::ManagerExt as AutostartManagerExt;
use tauri_plugin_global_shortcut::ShortcutState;
use tauri_plugin_opener::OpenerExt;

#[derive(Debug, Clone, Serialize)]
struct SystemPermissionsStatus {
    platform: String,
    accessibility: bool,
    screen_recording: bool,
}

#[tauri::command]
fn get_clipboard_settings(manager: State<'_, Arc<AppSettingsManager>>) -> ClipboardSettings {
    manager.get_clipboard_settings()
}

#[tauri::command]
fn save_clipboard_settings(
    app: AppHandle,
    app_settings: State<'_, Arc<AppSettingsManager>>,
    clipboard_manager: State<'_, Arc<ClipboardManager>>,
    settings: ClipboardSettings,
) -> Result<ClipboardSettings, String> {
    let saved = app_settings.set_clipboard_settings(settings)?;
    clipboard_manager.apply_settings(&app, &saved)?;
    Ok(saved)
}

#[tauri::command]
fn get_system_permissions() -> SystemPermissionsStatus {
    SystemPermissionsStatus {
        platform: std::env::consts::OS.to_string(),
        accessibility: paste::check_accessibility(false),
        screen_recording: screenshot::check_screen_recording(false),
    }
}

#[tauri::command]
fn request_system_permission(app: AppHandle, kind: String) -> SystemPermissionsStatus {
    #[cfg(target_os = "macos")]
    match kind.as_str() {
        "accessibility" => {
            let _ = paste::check_accessibility(true);
            let _ = app.opener().open_url(
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                None::<&str>,
            );
        }
        "screen_recording" => {
            let _ = screenshot::check_screen_recording(true);
            let _ = app.opener().open_url(
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                None::<&str>,
            );
        }
        _ => {}
    }

    #[cfg(not(target_os = "macos"))]
    {
        let _ = (&app, &kind);
    }

    get_system_permissions()
}

#[tauri::command]
fn get_app_language(manager: State<'_, Arc<AppSettingsManager>>) -> String {
    manager.get_language()
}

#[tauri::command]
fn set_app_language(
    app: AppHandle,
    app_settings: State<'_, Arc<AppSettingsManager>>,
    shortcut_manager: State<'_, Arc<ShortcutManager>>,
    language: String,
) -> Result<String, String> {
    let saved = app_settings.set_language(&language)?;
    let locale = app_settings.resolved_locale();
    let cfg = shortcut_manager.get_config();
    let _ = tray::refresh_tray_menu(&app, &cfg, locale);
    let _ = app.emit("app:language-changed", &saved);
    Ok(saved)
}

#[tauri::command]
fn get_app_theme(manager: State<'_, Arc<AppSettingsManager>>) -> String {
    manager.get_theme()
}

#[tauri::command]
fn set_app_theme(
    app: AppHandle,
    app_settings: State<'_, Arc<AppSettingsManager>>,
    theme: String,
) -> Result<String, String> {
    let saved = app_settings.set_theme(&theme)?;
    let tauri_theme = app_settings.tauri_theme();
    for (_label, win) in app.webview_windows() {
        let _ = win.set_theme(tauri_theme);
    }
    let _ = app.emit("app:theme-changed", &saved);
    Ok(saved)
}

#[tauri::command]
fn get_shortcuts(manager: State<'_, Arc<ShortcutManager>>) -> ShortcutConfig {
    manager.get_config()
}

#[tauri::command]
fn save_shortcuts(
    app: AppHandle,
    manager: State<'_, Arc<ShortcutManager>>,
    config: ShortcutConfig,
) -> Result<ShortcutConfig, String> {
    manager.update_config(&app, config)
}

#[tauri::command]
fn reset_shortcuts(
    app: AppHandle,
    manager: State<'_, Arc<ShortcutManager>>,
) -> Result<ShortcutConfig, String> {
    manager.update_config(&app, ShortcutConfig::default())
}

#[tauri::command]
fn set_shortcuts_paused(
    app: AppHandle,
    manager: State<'_, Arc<ShortcutManager>>,
    paused: bool,
) -> Result<(), String> {
    manager.set_paused(&app, paused)
}

#[tauri::command]
fn get_autostart_enabled(app: AppHandle) -> Result<bool, String> {
    app.autolaunch()
        .is_enabled()
        .map_err(|e| format!("读取开机自启状态失败: {e}"))
}

#[tauri::command]
fn set_autostart_enabled(app: AppHandle, enabled: bool) -> Result<bool, String> {
    let autolaunch = app.autolaunch();
    if enabled {
        autolaunch
            .enable()
            .map_err(|e| format!("开启开机自启失败: {e}"))?;
    } else {
        autolaunch
            .disable()
            .map_err(|e| format!("关闭开机自启失败: {e}"))?;
    }
    autolaunch
        .is_enabled()
        .map_err(|e| format!("读取开机自启状态失败: {e}"))
}

#[tauri::command]
fn list_translator_plugins(
    manager: State<'_, Arc<TranslateManager>>,
) -> Vec<TranslatorPluginView> {
    manager.list_plugins()
}

#[tauri::command]
fn translate_set_plugin_enabled(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    id: String,
    enabled: bool,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.set_plugin_enabled(&id, enabled)?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_set_plugin_default(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    id: String,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.set_plugin_default(&id)?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_move_plugin(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    id: String,
    direction: String,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.move_plugin(&id, &direction)?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_save_plugin_config(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    id: String,
    config: HashMap<String, String>,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.save_plugin_config(&id, config)?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_install_custom_plugin(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    spec_json: String,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.install_custom_plugin(&spec_json)?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_delete_custom_plugin(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
    id: String,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.delete_custom_plugin(&id)?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_reload_plugins(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
) -> Result<Vec<TranslatorPluginView>, String> {
    let list = manager.reload_custom_plugins()?;
    let _ = app.emit("translate:plugins-changed", ());
    Ok(list)
}

#[tauri::command]
fn translate_open_plugins_dir(
    app: AppHandle,
    manager: State<'_, Arc<TranslateManager>>,
) -> Result<(), String> {
    let dir = manager.plugins_dir_string();
    app.opener()
        .open_path(dir, None::<&str>)
        .map_err(|e| format!("打开插件目录失败: {e}"))
}

#[tauri::command]
async fn open_window(app: AppHandle, label: String) -> Result<(), String> {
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
    windows::hide_clipboard(&app);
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
async fn translate_open_with_text(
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
async fn screenshot_crop_to_editor(
    app: AppHandle,
    screenshot_manager: State<'_, Arc<ScreenshotManager>>,
    pin_manager: State<'_, Arc<PinManager>>,
    rect: CropRect,
) -> Result<(), String> {
    let (cropped_img, png_bytes) = screenshot_manager.take_cropped(&rect)?;

    windows::destroy_window_async(&app, "screenshot");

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
async fn editor_pin_png(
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
async fn editor_translate_png(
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
async fn editor_ocr_current(
    pin_manager: State<'_, Arc<PinManager>>,
) -> Result<Vec<OcrBlock>, String> {
    let png_bytes = pin_manager.get_editor_png_bytes()?;
    let task = tokio::task::spawn_blocking(move || ocr::recognize_png_text_only(&png_bytes));
    match tokio::time::timeout(std::time::Duration::from_secs(15), task).await {
        Ok(Ok(res)) => res,
        Ok(Err(e)) => Err(format!("OCR 后台任务异常: {e}")),
        Err(_) => Err("OCR 识别超时，请重试".to_string()),
    }
}

#[tauri::command]
async fn pin_ocr(
    pin_manager: State<'_, Arc<PinManager>>,
    label: String,
) -> Result<Vec<OcrBlock>, String> {
    let png_bytes = pin_manager.get_pin_png_bytes(&label)?;
    let task = tokio::task::spawn_blocking(move || ocr::recognize_png_text_only(&png_bytes));
    match tokio::time::timeout(std::time::Duration::from_secs(15), task).await {
        Ok(Ok(res)) => res,
        Ok(Err(e)) => Err(format!("OCR 后台任务异常: {e}")),
        Err(_) => Err("OCR 识别超时，请重试".to_string()),
    }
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
async fn pin_translate(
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
async fn screenshot_crop_and_translate(
    app: AppHandle,
    screenshot_manager: State<'_, Arc<ScreenshotManager>>,
    translate_manager: State<'_, Arc<TranslateManager>>,
    rect: CropRect,
    provider_id: Option<String>,
    target_lang: Option<String>,
) -> Result<(), String> {
    let (cropped_img, png_bytes) = screenshot_manager.take_cropped(&rect)?;

    windows::destroy_window_async(&app, "screenshot");

    screenshot::dispatch_image_translate(
        &app,
        translate_manager.inner(),
        cropped_img,
        png_bytes,
        provider_id,
        target_lang,
    )
}

#[cfg(target_os = "macos")]
fn handle_pinclip_protocol(
    app: &AppHandle,
    request: tauri::http::Request<Vec<u8>>,
) -> tauri::http::Response<Vec<u8>> {
    let raw_path = request.uri().path().trim_start_matches('/');
    let path = if raw_path.is_empty() {
        "index.html"
    } else {
        raw_path
    };

    let resolved = app.asset_resolver().get(path.to_string()).or_else(|| {
        if !path.contains('.') {
            app.asset_resolver().get("index.html".to_string())
        } else {
            None
        }
    });

    if let Some(asset) = resolved {
        return tauri::http::Response::builder()
            .status(200)
            .header(tauri::http::header::CONTENT_TYPE, asset.mime_type)
            .header(tauri::http::header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
            .body(asset.bytes)
            .unwrap_or_else(|_| tauri::http::Response::new(Vec::new()));
    }

    tauri::http::Response::builder()
        .status(404)
        .header(
            tauri::http::header::CONTENT_TYPE,
            "text/plain; charset=utf-8",
        )
        .body(b"Not Found".to_vec())
        .unwrap_or_else(|_| tauri::http::Response::new(Vec::new()))
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let builder = tauri::Builder::default();

    // Single-instance plugin MUST be registered first so duplicate launches focus the existing app.
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
        let _ = windows::show_window(app, "settings");
    }));

    #[cfg(target_os = "macos")]
    let builder = builder.register_uri_scheme_protocol("pinclip", |ctx, request| {
        handle_pinclip_protocol(ctx.app_handle(), request)
    });

    let app = builder
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_autostart::init(
            tauri_plugin_autostart::MacosLauncher::LaunchAgent,
            None,
        ))
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, shortcut, event| {
                    if event.state() == ShortcutState::Pressed {
                        if let Some(sm) = app.try_state::<Arc<ShortcutManager>>() {
                            sm.handle_shortcut(app, shortcut);
                        }
                    }
                })
                .build(),
        )
        .invoke_handler(tauri::generate_handler![
            get_app_language,
            set_app_language,
            get_app_theme,
            set_app_theme,
            get_clipboard_settings,
            save_clipboard_settings,
            get_system_permissions,
            request_system_permission,
            get_shortcuts,
            save_shortcuts,
            reset_shortcuts,
            set_shortcuts_paused,
            get_autostart_enabled,
            set_autostart_enabled,
            list_translator_plugins,
            translate_set_plugin_enabled,
            translate_set_plugin_default,
            translate_move_plugin,
            translate_save_plugin_config,
            translate_install_custom_plugin,
            translate_delete_custom_plugin,
            translate_reload_plugins,
            translate_open_plugins_dir,
            open_window,
            clipboard_list,
            clipboard_copy_item,
            clipboard_check_accessibility,
            clipboard_hide,
            clipboard_toggle_pin,
            clipboard_delete,
            clipboard_clear_unpinned,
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
            editor_ocr_current,
            pin_get_data,
            pin_copy,
            pin_translate,
            pin_ocr
        ])
        .setup(|app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            let data_dir = app
                .path()
                .app_data_dir()
                .map_err(|e| format!("Failed to resolve app data dir: {e}"))?;

            let app_settings = AppSettingsManager::new(&data_dir)?;
            let initial_locale = app_settings.resolved_locale();
            let initial_clipboard_settings = app_settings.get_clipboard_settings();
            app.manage(app_settings);

            let clipboard_manager = ClipboardManager::new(&data_dir, &initial_clipboard_settings)?;
            app.manage(clipboard_manager.clone());
            listener::spawn_listener(app.handle().clone(), clipboard_manager);

            let translate_manager = TranslateManager::new(&data_dir)?;
            app.manage(translate_manager);

            let screenshot_manager = ScreenshotManager::new();
            app.manage(screenshot_manager);

            let pin_manager = PinManager::new();
            app.manage(pin_manager);

            let shortcut_manager = ShortcutManager::new(&data_dir)?;
            let current_shortcuts = shortcut_manager.get_config();
            shortcut_manager.register_current(app.handle());
            app.manage(shortcut_manager);

            tray::setup_tray(app.handle(), &current_shortcuts, initial_locale)?;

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
