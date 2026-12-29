mod backup;
pub(crate) mod capture;
mod clipboard;
mod developer;
mod packs;
mod privacy;
mod recording;
mod settings;
mod translate;

use serde::Deserialize;
use serde_json::Value;

use crate::PinClipHandle;

fn parse_payload<T: for<'de> Deserialize<'de>>(payload: Value) -> Result<T, String> {
    serde_json::from_value(payload).map_err(|e| format!("Invalid action payload: {e}"))
}

fn default_true() -> bool {
    true
}

pub(super) fn dispatch(
    handle: &PinClipHandle,
    action: &str,
    payload: Value,
) -> Result<Value, String> {
    match action {
        "get_data_dir" => settings::get_data_dir(&handle.core),
        "get_app_settings" => settings::get_app_settings(&handle.core),
        "set_language" => settings::set_language(handle, payload),
        "set_theme" => settings::set_theme(handle, payload),
        "set_motion_level" => settings::set_motion_level(handle, payload),
        "set_pin_focus_glow" => settings::set_pin_focus_glow(handle, payload),
        "set_privacy_redact_avatars" => settings::set_privacy_redact_avatars(handle, payload),
        "save_clipboard_settings" => settings::save_clipboard_settings(&handle.core, payload),
        "get_system_permissions" => settings::get_system_permissions(&handle.core, payload),
        "get_shortcuts" => settings::get_shortcuts(&handle.core),
        "save_shortcuts" => settings::save_shortcuts(handle, payload),
        "reset_shortcuts" => settings::reset_shortcuts(handle),
        "clipboard_list" => clipboard::clipboard_list(&handle.core, payload),
        "clipboard_list_known_apps" => clipboard::clipboard_list_known_apps(&handle.core),
        #[cfg(target_os = "macos")]
        "clipboard_note_app_deactivation" => {
            clipboard::clipboard_note_app_deactivation(&handle.core, payload)
        }
        "paste_stack_state" => clipboard::paste_stack_state(&handle.core),
        "paste_stack_start" => clipboard::paste_stack_start(&handle.core),
        "paste_stack_stop" => clipboard::paste_stack_stop(&handle.core),
        "paste_stack_set_recording" => clipboard::paste_stack_set_recording(&handle.core, payload),
        "paste_stack_set_order" => clipboard::paste_stack_set_order(&handle.core, payload),
        "paste_stack_enqueue" => clipboard::paste_stack_enqueue(&handle.core, payload),
        "paste_stack_skip" => clipboard::paste_stack_skip(&handle.core),
        "paste_stack_clear" => clipboard::paste_stack_clear(&handle.core),
        "paste_stack_paste_next" => clipboard::paste_stack_paste_next(&handle.core, payload),
        "clipboard_get_content" => clipboard::clipboard_get_content(&handle.core, payload),
        "clipboard_capture_frontmost" => clipboard::clipboard_capture_frontmost(),
        "clipboard_restore_previous" => clipboard::clipboard_restore_previous(),
        "clipboard_copy_item" => clipboard::clipboard_copy_item(&handle.core, payload),
        "clipboard_copy_text" => clipboard::clipboard_copy_text(&handle.core, payload),
        "clipboard_copy_file_paths" => clipboard::clipboard_copy_file_paths(&handle.core, payload),
        "clipboard_update_snippet" => clipboard::clipboard_update_snippet(&handle.core, payload),
        "clipboard_toggle_pin" => clipboard::clipboard_toggle_pin(&handle.core, payload),
        "clipboard_delete" => clipboard::clipboard_delete(&handle.core, payload),
        "clipboard_clear_unpinned" => clipboard::clipboard_clear_unpinned(&handle.core),
        "capture_selected_text" => clipboard::capture_selected_text(&handle.core),
        "list_translator_plugins" => translate::list_translator_plugins(&handle.core),
        "translate_set_plugin_enabled" => translate::translate_set_plugin_enabled(handle, payload),
        "translate_set_plugin_default" => translate::translate_set_plugin_default(handle, payload),
        "translate_move_plugin" => translate::translate_move_plugin(handle, payload),
        "translate_save_plugin_config" => translate::translate_save_plugin_config(handle, payload),
        "translate_install_custom_plugin" => {
            translate::translate_install_custom_plugin(handle, payload)
        }
        "translate_delete_custom_plugin" => {
            translate::translate_delete_custom_plugin(handle, payload)
        }
        "translate_reload_plugins" => translate::translate_reload_plugins(handle),
        "translate_get_plugins_dir" => translate::translate_get_plugins_dir(&handle.core),
        "translate_debug_log_state" => translate::translate_debug_log_state(&handle.core),
        "translate_set_debug_logging" => translate::translate_set_debug_logging(handle, payload),
        "translate_clear_debug_logs" => translate::translate_clear_debug_logs(handle),
        "translate_history_list" => translate::translate_history_list(&handle.core, payload),
        "translate_history_toggle_star" => {
            translate::translate_history_toggle_star(handle, payload)
        }
        "translate_history_delete" => translate::translate_history_delete(handle, payload),
        "translate_history_clear" => translate::translate_history_clear(handle, payload),
        "translate_history_export" => translate::translate_history_export(&handle.core, payload),
        "translate_glossary_list" => translate::translate_glossary_list(&handle.core),
        "translate_glossary_save" => translate::translate_glossary_save(&handle.core, payload),
        "translate_text" => translate::translate_text(handle, payload),
        "translate_text_multi" => translate::translate_text_multi(handle, payload),
        "translate_stream_start" => translate::translate_stream_start(handle, payload),
        "translate_stream_state" => translate::translate_stream_state(&handle.core, payload),
        "translate_stream_cancel" => translate::translate_stream_cancel(&handle.core),
        "translate_test_provider" => translate::translate_test_provider(handle, payload),
        "translate_retranslate_blocks" => translate::translate_retranslate_blocks(handle, payload),
        "backup_get_config" => backup::backup_get_config(&handle.core),
        "backup_save_config" => backup::backup_save_config(&handle.core, payload),
        "backup_icloud_status" => backup::backup_icloud_status(&handle.core),
        "backup_auto_tick" => backup::backup_auto_tick(&handle.core),
        "backup_list_versions" => backup::backup_list_versions(&handle.core),
        "backup_get_state" => backup::backup_get_state(&handle.core),
        "backup_run" => backup::backup_run(&handle.core, payload),
        "backup_restore" => backup::backup_restore(handle, payload),
        "capture_monitor" => capture::capture_monitor(payload),
        "crop_image_file" => capture::crop_image_file(payload),
        "ocr_image_file" => capture::ocr_image_file(&handle.core, payload),
        "ocr_blocks_to_table" => capture::ocr_blocks_to_table(payload),
        "ocr_table_from_image_file" => capture::ocr_table_from_image_file(&handle.core, payload),
        "privacy_begin_selection" => privacy::privacy_begin_selection(handle),
        "privacy_end_selection" => privacy::privacy_end_selection(handle, payload),
        "detect_privacy_regions" => privacy::detect_privacy_regions(&handle.core, payload),
        "packs_list" => packs::packs_list(&handle.core, payload),
        "pack_install" => packs::pack_install(&handle.core, payload),
        "pack_remove" => packs::pack_remove(&handle.core, payload),
        "translate_image_file" => translate::translate_image_file(handle, payload),
        "copy_image_file_to_clipboard" => capture::copy_image_file_to_clipboard(payload),
        "save_image_file_to_desktop" => capture::save_image_file_to_desktop(payload),
        "dev_inspect_text" => developer::dev_inspect_text(payload),
        "dev_identifier_cases" => developer::dev_identifier_cases(payload),
        "dev_diff_text" | "dev_diff_patch" => developer::dev_diff(action, payload),
        "dev_generate_qr_png" => developer::dev_generate_qr_png(payload),
        "recorder_status" => recording::recorder_status(payload),
        "recorder_start" => recording::recorder_start(payload),
        "recorder_stop" => recording::recorder_stop(),
        "recorder_cancel" => recording::recorder_cancel(),
        "scroll_start" => capture::scroll_start(&handle.core, payload),
        "scroll_finish" => capture::scroll_finish(&handle.core, payload),
        "scroll_cancel" => capture::scroll_cancel(&handle.core, payload),
        "detect_qr_in_image_file" => capture::detect_qr_in_image_file(payload),
        "trim_memory" => settings::trim_memory(&handle.core),
        other => Err(format!("Unsupported PinClip FFI action: {other}")),
    }
}
