use std::collections::HashMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use pinclip_core::backup::BackupConfig;
use pinclip_core::clipboard::{paste, ClipQuery};
use pinclip_core::dev_tools;
use pinclip_core::diff;
use pinclip_core::imaging::{self, CropRect};
use pinclip_core::qr_gen;
use pinclip_core::settings::{AppSettings, ClipboardSettings};
use pinclip_core::shortcuts::ShortcutConfig;
use pinclip_core::packs;
use pinclip_core::privacy;
use pinclip_core::privacy_scan::{PrivacyImage, PrivacyScan};
use pinclip_core::recorder;
use pinclip_core::scroll_stitch::MIN_CAPTURE_DIM;
use pinclip_core::translate::{
    ocr, GlossaryEntry, MultiTranslateRequest, TranslateRequest, TranslatedBlock,
};
use pinclip_core::{default_data_dir, PinClipCore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub type PinClipEventCallback = extern "C" fn(*const c_char, *mut c_void);

#[derive(Clone, Copy)]
struct CallbackSlot {
    cb: PinClipEventCallback,
    user_data: usize,
}

pub struct PinClipHandle {
    core: PinClipCore,
    callback: Arc<Mutex<Option<CallbackSlot>>>,
    privacy_selections: Mutex<PrivacySelections>,
}

#[derive(Default)]
struct PrivacySelections {
    next_id: u64,
    scans: HashMap<u64, Arc<Mutex<PrivacyScan>>>,
}

impl PinClipHandle {
    fn emit_event(&self, name: &str) {
        emit_to_slot(&self.callback, name);
    }
}

fn emit_to_slot(slot_lock: &Arc<Mutex<Option<CallbackSlot>>>, name: &str) {
    let slot = slot_lock.lock().ok().and_then(|g| *g);
    if let Some(slot) = slot {
        if let Ok(c_name) = CString::new(name) {
            (slot.cb)(c_name.as_ptr(), slot.user_data as *mut c_void);
        }
    }
}

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"Invalid UTF-8/NUL in response\"}").unwrap())
        .into_raw()
}

fn ok_envelope<T: Serialize>(data: T) -> String {
    serde_json::to_string(&json!({ "ok": true, "data": data }))
        .unwrap_or_else(|e| err_envelope(format!("Serialization error: {e}")))
}

fn err_envelope(message: impl Into<String>) -> String {
    serde_json::to_string(&json!({ "ok": false, "error": message.into() }))
        .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"Serialization error\"}".to_string())
}

fn read_optional_cstr(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(str::to_string)
}

fn panic_payload_message(payload: Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown panic".to_string()
    }
}

/// # Safety
/// `data_dir_utf8` may be null or a valid NUL-terminated UTF-8 string.
/// `out_error` may be null or a valid writable pointer to receive an allocated error string.
#[no_mangle]
pub unsafe extern "C" fn pinclip_create(
    data_dir_utf8: *const c_char,
    out_error: *mut *mut c_char,
) -> *mut PinClipHandle {
    let data_dir = match read_optional_cstr(data_dir_utf8) {
        Some(s) if !s.trim().is_empty() => PathBuf::from(s),
        _ => default_data_dir(),
    };

    let created = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        PinClipCore::new(&data_dir)
    }))
    .unwrap_or_else(|p| Err(format!("Internal panic during init: {}", panic_payload_message(p))));

    match created {
        Ok(core) => {
            let callback: Arc<Mutex<Option<CallbackSlot>>> = Arc::new(Mutex::new(None));
            let cb_for_clip = callback.clone();
            core.clipboard
                .set_on_changed(Some(Arc::new(move || emit_to_slot(&cb_for_clip, "clipboard:changed"))));
            let cb_for_stack = callback.clone();
            core.clipboard.set_on_stack_changed(Some(Arc::new(move || {
                emit_to_slot(&cb_for_stack, "clipboard:stack-changed")
            })));

            Box::into_raw(Box::new(PinClipHandle {
                core,
                callback,
                privacy_selections: Mutex::new(PrivacySelections::default()),
            }))
        }
        Err(err) => {
            if !out_error.is_null() {
                unsafe {
                    *out_error = to_c_string(err);
                }
            }
            std::ptr::null_mut()
        }
    }
}

/// # Safety
/// `handle` must be null or a pointer previously returned by `pinclip_create`, called at most once.
#[no_mangle]
pub unsafe extern "C" fn pinclip_destroy(handle: *mut PinClipHandle) {
    if handle.is_null() {
        return;
    }
    let boxed = unsafe { Box::from_raw(handle) };
    recorder::cancel_active();
    boxed.core.scroll.cancel(None);
    boxed.core.translate.cancel_stream();
    boxed.core.stop_clipboard_watcher();
    if let Ok(mut guard) = boxed.callback.lock() {
        *guard = None;
    };
}

/// # Safety
/// `handle` must be null or a valid live `PinClipHandle` pointer.
#[no_mangle]
pub unsafe extern "C" fn pinclip_set_event_callback(
    handle: *mut PinClipHandle,
    callback: Option<PinClipEventCallback>,
    user_data: *mut c_void,
) {
    if handle.is_null() {
        return;
    }
    let handle = unsafe { &*handle };
    if let Ok(mut guard) = handle.callback.lock() {
        *guard = callback.map(|cb| CallbackSlot {
            cb,
            user_data: user_data as usize,
        });
    }
}

/// # Safety
/// `handle` must be null or a valid live `PinClipHandle` pointer.
#[no_mangle]
pub unsafe extern "C" fn pinclip_start_clipboard_watcher(handle: *mut PinClipHandle) {
    if handle.is_null() {
        return;
    }
    let handle = unsafe { &*handle };
    handle.core.start_clipboard_watcher();
}

/// # Safety
/// `handle` must be null or a valid live `PinClipHandle` pointer.
#[no_mangle]
pub unsafe extern "C" fn pinclip_stop_clipboard_watcher(handle: *mut PinClipHandle) {
    if handle.is_null() {
        return;
    }
    let handle = unsafe { &*handle };
    handle.core.stop_clipboard_watcher();
}

/// # Safety
/// `ptr` must be null or a string previously returned by `pinclip_ffi`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn pinclip_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    unsafe {
        let _ = CString::from_raw(ptr);
    }
}

fn validate_bgra_buffer_len(
    width: u32,
    height: u32,
    stride: u32,
    buffer_len: Option<usize>,
) -> Result<usize, String> {
    if width < MIN_CAPTURE_DIM || height < MIN_CAPTURE_DIM {
        return Err("长截图选区过小（至少 48×48）".to_string());
    }
    let min_stride = (width as usize)
        .checked_mul(4)
        .ok_or_else(|| "长截图宽度溢出".to_string())?;
    let stride_bytes = stride as usize;
    if stride_bytes < min_stride {
        return Err("帧行步长小于图像宽度".to_string());
    }
    let total_bytes = stride_bytes
        .checked_mul(height as usize)
        .ok_or_else(|| "帧缓冲区尺寸溢出".to_string())?;
    if total_bytes > isize::MAX as usize {
        return Err("帧缓冲区超出内存上限".to_string());
    }
    if let Some(len) = buffer_len {
        if total_bytes > len {
            return Err("帧缓冲区长度不足".to_string());
        }
    }
    Ok(total_bytes)
}

/// # Safety
/// `handle` must be a valid live `PinClipHandle`; `bgra` must point to at least `stride * height` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn pinclip_scroll_push_bgra(
    handle: *mut PinClipHandle,
    bgra: *const u8,
    width: u32,
    height: u32,
    stride: u32,
) -> *mut c_char {
    if handle.is_null() || bgra.is_null() {
        return to_c_string(err_envelope("Invalid scrolling frame buffer"));
    }
    let total_bytes = match validate_bgra_buffer_len(width, height, stride, None) {
        Ok(n) => n,
        Err(err) => return to_c_string(err_envelope(err)),
    };
    let handle = unsafe { &*handle };
    let slice = unsafe { std::slice::from_raw_parts(bgra, total_bytes) };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        handle
            .core
            .scroll
            .push_bgra(None, slice, width, height, stride, true)
    }))
    .unwrap_or_else(|p| {
        Err(format!(
            "Internal panic in scroll_push_bgra: {}",
            panic_payload_message(p)
        ))
    });

    match result {
        Ok(val) => to_c_string(ok_envelope(val)),
        Err(err) => to_c_string(err_envelope(err)),
    }
}

/// # Safety
/// `handle` must be a valid live `PinClipHandle`; `bgra` must point to at least `buffer_len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn pinclip_scroll_push_bgra_v2(
    handle: *mut PinClipHandle,
    session_id: u64,
    bgra: *const u8,
    buffer_len: usize,
    width: u32,
    height: u32,
    stride: u32,
    include_preview: bool,
) -> *mut c_char {
    if handle.is_null() || bgra.is_null() {
        return to_c_string(err_envelope("Invalid scrolling frame buffer"));
    }
    let total_bytes = match validate_bgra_buffer_len(width, height, stride, Some(buffer_len)) {
        Ok(n) => n,
        Err(err) => return to_c_string(err_envelope(err)),
    };
    let handle = unsafe { &*handle };
    let slice = unsafe { std::slice::from_raw_parts(bgra, total_bytes) };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        handle.core.scroll.push_bgra(
            Some(session_id),
            slice,
            width,
            height,
            stride,
            include_preview,
        )
    }))
    .unwrap_or_else(|p| {
        Err(format!(
            "Internal panic in scroll_push_bgra_v2: {}",
            panic_payload_message(p)
        ))
    });

    match result {
        Ok(val) => to_c_string(ok_envelope(val)),
        Err(err) => to_c_string(err_envelope(err)),
    }
}

/// # Safety
/// `handle` must point to a live PinClipHandle. A non-null `bgra` must point to
/// `buffer_len` readable, immutable bytes for the duration of this call.
/// `bundled_packs_dir` must be null or a NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn pinclip_privacy_scan_bgra(
    handle: *mut PinClipHandle,
    selection_id: u64,
    bgra: *const u8,
    buffer_len: usize,
    width: u32,
    height: u32,
    include_text: bool,
    include_avatars: bool,
    bundled_packs_dir: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return to_c_string(err_envelope("Null PinClipHandle"));
    }
    let handle = unsafe { &*handle };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let scan = handle.privacy_selections.lock().map_err(|_| "Privacy selection lock failed")?
            .scans.get(&selection_id).cloned().ok_or("Privacy selection ended")?;
        let image = if bgra.is_null() {
            if buffer_len != 0 || width != 0 || height != 0 {
                return Err("Missing privacy pixel buffer".to_string());
            }
            None
        } else {
            let len = PrivacyImage::byte_len(width, height)?;
            if buffer_len < len {
                return Err("Incomplete privacy pixel buffer".to_string());
            }
            // The caller owns this buffer and keeps it alive until the scoped workers join.
            let pixels = unsafe { std::slice::from_raw_parts(bgra, len) };
            Some(PrivacyImage::from_bgra(pixels, width, height)?)
        };
        let bundled = read_optional_cstr(bundled_packs_dir);
        let options = privacy::PrivacyDetectOptions { include_text, include_avatars };
        let mut scan = scan.lock().map_err(|_| "Privacy scan lock failed")?;
        Ok(scan.scan(image, &handle.core.data_dir, bundled.as_deref().map(Path::new), options))
    }));
    to_c_string(match result {
        Ok(Ok(data)) => ok_envelope(data),
        Ok(Err(err)) => err_envelope(err),
        Err(panic) => err_envelope(format!("Privacy scan failed: {}", panic_payload_message(panic))),
    })
}

/// # Safety
/// `handle` must be a valid live `PinClipHandle`; `action_utf8` and `payload_json_utf8` must be valid UTF-8 C strings (or null).
#[no_mangle]
pub unsafe extern "C" fn pinclip_invoke(
    handle: *mut PinClipHandle,
    action_utf8: *const c_char,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() {
        return to_c_string(err_envelope("Null PinClipHandle"));
    }
    let Some(action) = read_optional_cstr(action_utf8) else {
        return to_c_string(err_envelope("Missing or invalid UTF-8 action name"));
    };
    let payload_str = match read_optional_cstr(payload_json_utf8) {
        Some(value) => value,
        None if payload_json_utf8.is_null() => String::new(),
        None => return to_c_string(err_envelope("Invalid UTF-8 payload")),
    };
    let payload: Value = if payload_str.trim().is_empty() {
        Value::Object(serde_json::Map::new())
    } else {
        match serde_json::from_str(&payload_str) {
            Ok(v) => v,
            Err(e) => return to_c_string(err_envelope(format!("Invalid JSON payload: {e}"))),
        }
    };

    let handle = unsafe { &*handle };
    let response = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        dispatch(handle, &action, payload)
    })) {
        Ok(Ok(data)) => ok_envelope(data),
        Ok(Err(err)) => err_envelope(err),
        Err(panic_payload) => err_envelope(format!(
            "Internal panic in action '{action}': {}",
            panic_payload_message(panic_payload)
        )),
    };
    to_c_string(response)
}

#[derive(Serialize)]
struct AppSettingsSnapshot {
    #[serde(flatten)]
    settings: AppSettings,
    resolved_locale: &'static str,
}

#[derive(Serialize)]
struct ImageTranslateFileResult {
    png_path: String,
    image_width: u32,
    image_height: u32,
    provider_id: String,
    detected_source_lang: Option<String>,
    resolved_target_lang: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    fallback_from: Option<String>,
    blocks: Vec<TranslatedBlock>,
}

fn parse_payload<T: for<'de> Deserialize<'de>>(payload: Value) -> Result<T, String> {
    serde_json::from_value(payload).map_err(|e| format!("Invalid action payload: {e}"))
}

// Legacy callers pass an empty object. A malformed non-empty request must
// never become an unconditional operation on the current capture.
fn scroll_session_id(payload: &Value) -> Result<Option<u64>, String> {
    match payload {
        Value::Object(map) if map.is_empty() => Ok(None),
        Value::Object(map) if map.len() == 1 => map
            .get("session_id")
            .and_then(Value::as_u64)
            .filter(|&id| id > 0)
            .map(Some)
            .ok_or_else(|| "Invalid scroll session_id".to_string()),
        _ => Err("Invalid scroll session payload".to_string()),
    }
}

fn dispatch(handle: &PinClipHandle, action: &str, payload: Value) -> Result<Value, String> {
    let core = &handle.core;

    match action {
        "get_data_dir" => Ok(json!(core.data_dir.to_string_lossy().to_string())),

        "get_app_settings" => {
            let snapshot = AppSettingsSnapshot {
                settings: core.settings.get_all(),
                resolved_locale: core.settings.resolved_locale(),
            };
            serde_json::to_value(snapshot).map_err(|e| e.to_string())
        }

        "set_language" => {
            #[derive(Deserialize)]
            struct Req {
                language: String,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.settings.set_language(&req.language)?;
            handle.emit_event("app:language-changed");
            Ok(json!({
                "language": saved,
                "resolved_locale": core.settings.resolved_locale(),
            }))
        }

        "set_theme" => {
            #[derive(Deserialize)]
            struct Req {
                theme: String,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.settings.set_theme(&req.theme)?;
            handle.emit_event("app:theme-changed");
            Ok(json!(saved))
        }

        "set_motion_level" => {
            #[derive(Deserialize)]
            struct Req {
                motion_level: String,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.settings.set_motion_level(&req.motion_level)?;
            handle.emit_event("app:motion-changed");
            Ok(json!(saved))
        }

        "set_pin_focus_glow" => {
            #[derive(Deserialize)]
            struct Req {
                enabled: bool,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.settings.set_pin_focus_glow(req.enabled)?;
            handle.emit_event("app:pin-glow-changed");
            Ok(json!(saved))
        }

        "set_privacy_redact_avatars" => {
            #[derive(Deserialize)]
            struct Req {
                enabled: bool,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.settings.set_privacy_redact_avatars(req.enabled)?;
            handle.emit_event("app:privacy-avatars-changed");
            Ok(json!(saved))
        }

        "save_clipboard_settings" => {
            let req: ClipboardSettings = parse_payload(payload)?;
            let saved = core.settings.set_clipboard_settings(req)?;
            let _ = core.clipboard.apply_settings(&saved)?;
            serde_json::to_value(saved).map_err(|e| e.to_string())
        }

        "get_system_permissions" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                prompt_accessibility: bool,
                #[serde(default)]
                prompt_screen: bool,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let status = core
                .system_permissions(req.prompt_accessibility, req.prompt_screen);
            serde_json::to_value(status).map_err(|e| e.to_string())
        }

        "get_shortcuts" => {
            serde_json::to_value(core.shortcuts.get()).map_err(|e| e.to_string())
        }

        "save_shortcuts" => {
            let cfg: ShortcutConfig = parse_payload(payload)?;
            let saved = core.shortcuts.update(cfg)?;
            handle.emit_event("shortcuts:changed");
            serde_json::to_value(saved).map_err(|e| e.to_string())
        }

        "reset_shortcuts" => {
            let saved = core.shortcuts.reset()?;
            handle.emit_event("shortcuts:changed");
            serde_json::to_value(saved).map_err(|e| e.to_string())
        }

        "clipboard_list" => {
            let query: ClipQuery = parse_payload(payload).unwrap_or_default();
            let items = core.clipboard.list(&query)?;
            serde_json::to_value(items).map_err(|e| e.to_string())
        }

        "clipboard_list_known_apps" => {
            let apps = core.clipboard.list_known_apps()?;
            serde_json::to_value(apps).map_err(|e| e.to_string())
        }

        #[cfg(target_os = "macos")]
        "clipboard_note_app_deactivation" => {
            #[derive(Deserialize)]
            struct Deactivation {
                id: String,
                name: String,
                change_count: i64,
            }
            let event: Deactivation = parse_payload(payload)?;
            let source = pinclip_core::clipboard::SourceApp { id: event.id, name: event.name };
            core.clipboard.note_app_deactivation(&source, event.change_count);
            Ok(serde_json::Value::Null)
        }

        "paste_stack_state" => {
            let snap = core.clipboard.paste_stack_state()?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_start" => {
            let snap = core.clipboard.paste_stack_start()?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_stop" => {
            let snap = core.clipboard.paste_stack_stop()?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_set_recording" => {
            #[derive(Deserialize)]
            struct Req {
                recording: bool,
            }
            let req: Req = parse_payload(payload)?;
            let snap = core.clipboard.paste_stack_set_recording(req.recording)?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_set_order" => {
            #[derive(Deserialize)]
            struct Req {
                order: pinclip_core::clipboard::PasteStackOrder,
            }
            let req: Req = parse_payload(payload)?;
            let snap = core.clipboard.paste_stack_set_order(req.order)?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_enqueue" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
            }
            let req: Req = parse_payload(payload)?;
            let snap = core.clipboard.paste_stack_enqueue_item(req.id)?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_skip" => {
            let snap = core.clipboard.paste_stack_skip()?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_clear" => {
            let snap = core.clipboard.paste_stack_clear()?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }

        "paste_stack_paste_next" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default = "default_true")]
                auto_paste: bool,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let res = core.clipboard.paste_stack_paste_next(req.auto_paste)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }

        "clipboard_get_content" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
            }
            let req: Req = parse_payload(payload)?;
            let content = core.clipboard.get_item_content(req.id)?;
            Ok(json!(content))
        }

        "clipboard_capture_frontmost" => {
            paste::capture_frontmost_app();
            Ok(Value::Null)
        }

        "clipboard_restore_previous" => {
            paste::restore_previous_app();
            Ok(Value::Null)
        }

        "clipboard_copy_item" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
                #[serde(default = "default_true")]
                auto_paste: bool,
            }
            let req: Req = parse_payload(payload)?;
            let res = core.clipboard.copy_item(req.id, req.auto_paste)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }

        "clipboard_copy_text" => {
            #[derive(Deserialize)]
            struct Req {
                text: String,
                #[serde(default = "default_true")]
                auto_paste: bool,
            }
            let req: Req = parse_payload(payload)?;
            let res = core.clipboard.copy_text(&req.text, req.auto_paste)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }

        "clipboard_copy_file_paths" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
                #[serde(default = "default_true")]
                auto_paste: bool,
            }
            let req: Req = parse_payload(payload)?;
            let res = core.clipboard.copy_file_paths(req.id, req.auto_paste)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }

        "clipboard_update_snippet" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
                #[serde(default)]
                note: Option<String>,
                #[serde(default)]
                content: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let updated = core.clipboard.update_snippet(
                req.id,
                req.note.as_deref(),
                req.content.as_deref(),
            )?;
            serde_json::to_value(updated).map_err(|e| e.to_string())
        }

        "clipboard_toggle_pin" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
            }
            let req: Req = parse_payload(payload)?;
            let pinned = core.clipboard.toggle_pin(req.id)?;
            Ok(json!(pinned))
        }

        "clipboard_delete" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
            }
            let req: Req = parse_payload(payload)?;
            core.clipboard.delete(req.id)?;
            Ok(Value::Null)
        }

        "clipboard_clear_unpinned" => {
            core.clipboard.clear_unpinned()?;
            Ok(Value::Null)
        }

        "capture_selected_text" => {
            let selected = paste::capture_selected_text(&core.clipboard);
            Ok(json!(selected))
        }

        "list_translator_plugins" => {
            serde_json::to_value(core.translate.list_plugins()).map_err(|e| e.to_string())
        }

        "translate_set_plugin_enabled" => {
            #[derive(Deserialize)]
            struct Req {
                id: String,
                enabled: bool,
            }
            let req: Req = parse_payload(payload)?;
            let list = core.translate.set_plugin_enabled(&req.id, req.enabled)?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_set_plugin_default" => {
            #[derive(Deserialize)]
            struct Req {
                id: String,
            }
            let req: Req = parse_payload(payload)?;
            let list = core.translate.set_plugin_default(&req.id)?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_move_plugin" => {
            #[derive(Deserialize)]
            struct Req {
                id: String,
                direction: String,
            }
            let req: Req = parse_payload(payload)?;
            let list = core.translate.move_plugin(&req.id, &req.direction)?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_save_plugin_config" => {
            #[derive(Deserialize)]
            struct Req {
                id: String,
                config: HashMap<String, String>,
            }
            let req: Req = parse_payload(payload)?;
            let list = core.translate.save_plugin_config(&req.id, req.config)?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_install_custom_plugin" => {
            #[derive(Deserialize)]
            struct Req {
                spec_json: String,
            }
            let req: Req = parse_payload(payload)?;
            let list = core.translate.install_custom_plugin(&req.spec_json)?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_delete_custom_plugin" => {
            #[derive(Deserialize)]
            struct Req {
                id: String,
            }
            let req: Req = parse_payload(payload)?;
            let list = core.translate.delete_custom_plugin(&req.id)?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_reload_plugins" => {
            let list = core.translate.reload_custom_plugins()?;
            handle.emit_event("translate:plugins-changed");
            serde_json::to_value(list).map_err(|e| e.to_string())
        }

        "translate_get_plugins_dir" => Ok(json!(core.translate.plugins_dir_string())),

        "translate_debug_log_state" => {
            serde_json::to_value(core.translate.plugin_debug_log_state())
                .map_err(|e| e.to_string())
        }

        "translate_set_debug_logging" => {
            #[derive(Deserialize)]
            struct Req {
                enabled: bool,
            }
            let req: Req = parse_payload(payload)?;
            let state = core.translate.set_plugin_debug_logging(req.enabled);
            handle.emit_event("translate:debug-log-changed");
            serde_json::to_value(state).map_err(|e| e.to_string())
        }

        "translate_clear_debug_logs" => {
            let state = core.translate.clear_plugin_debug_logs();
            handle.emit_event("translate:debug-log-changed");
            serde_json::to_value(state).map_err(|e| e.to_string())
        }

        "translate_history_list" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                query: Option<String>,
                #[serde(default)]
                limit: Option<u32>,
                #[serde(default)]
                starred_only: bool,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let items = core
                .translate
                .history_list(req.query.as_deref(), req.limit, req.starred_only)?;
            serde_json::to_value(items).map_err(|e| e.to_string())
        }

        "translate_history_toggle_star" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
            }
            let req: Req = parse_payload(payload)?;
            let starred = core.translate.history_toggle_star(req.id)?;
            handle.emit_event("translate:history-changed");
            Ok(json!(starred))
        }

        "translate_history_delete" => {
            #[derive(Deserialize)]
            struct Req {
                id: i64,
            }
            let req: Req = parse_payload(payload)?;
            core.translate.history_delete(req.id)?;
            handle.emit_event("translate:history-changed");
            Ok(Value::Null)
        }

        "translate_history_clear" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                keep_starred: bool,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            core.translate.history_clear(req.keep_starred)?;
            handle.emit_event("translate:history-changed");
            Ok(Value::Null)
        }

        "translate_history_export" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                format: Option<String>,
                #[serde(default)]
                starred_only: bool,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let fmt = req.format.as_deref().unwrap_or("markdown");
            let content = core.translate.history_export(fmt, req.starred_only)?;
            Ok(json!(content))
        }

        "translate_glossary_list" => {
            serde_json::to_value(core.translate.list_glossary()).map_err(|e| e.to_string())
        }

        "translate_glossary_save" => {
            #[derive(Deserialize)]
            struct Req {
                entries: Vec<GlossaryEntry>,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.translate.save_glossary(req.entries)?;
            serde_json::to_value(saved).map_err(|e| e.to_string())
        }

        "translate_text" => {
            let req: TranslateRequest = parse_payload(payload)?;
            let res = core.runtime()?.block_on(core.translate.translate(req));
            if core.translate.is_plugin_debug_logging() {
                handle.emit_event("translate:debug-log-changed");
            }
            let resp = res?;
            handle.emit_event("translate:history-changed");
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }

        "translate_text_multi" => {
            let req: MultiTranslateRequest = parse_payload(payload)?;
            let res = core.runtime()?.block_on(core.translate.translate_multi(req));
            if core.translate.is_plugin_debug_logging() {
                handle.emit_event("translate:debug-log-changed");
            }
            let resp = res?;
            handle.emit_event("translate:history-changed");
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }

        "translate_stream_start" => {
            let req: TranslateRequest = parse_payload(payload)?;
            let cb_update = handle.callback.clone();
            let cb_history = handle.callback.clone();
            let cb_debug = handle.callback.clone();
            let job_id = core.translate.start_stream(
                core.runtime()?,
                req,
                Arc::new(move || emit_to_slot(&cb_update, "translate:stream-updated")),
                Arc::new(move || emit_to_slot(&cb_history, "translate:history-changed")),
                Arc::new(move || emit_to_slot(&cb_debug, "translate:debug-log-changed")),
            )?;
            Ok(json!({ "job_id": job_id }))
        }

        "translate_stream_state" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                job_id: Option<u64>,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let state = core.translate.stream_state(req.job_id);
            serde_json::to_value(state).map_err(|e| e.to_string())
        }

        "translate_stream_cancel" => {
            core.translate.cancel_stream();
            Ok(Value::Null)
        }

        "translate_test_provider" => {
            #[derive(Deserialize)]
            struct Req {
                provider_id: String,
            }
            let req: Req = parse_payload(payload)?;
            let res = core
                .runtime()?
                .block_on(core.translate.test_provider(&req.provider_id));
            if core.translate.is_plugin_debug_logging() {
                handle.emit_event("translate:debug-log-changed");
            }
            let resp = res?;
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }

        "translate_retranslate_blocks" => {
            #[derive(Deserialize)]
            struct Req {
                blocks: Vec<TranslatedBlock>,
                provider_id: Option<String>,
                target_lang: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let res = core
                .runtime()?
                .block_on(core.translate.retranslate_blocks(
                    req.blocks,
                    req.provider_id,
                    req.target_lang,
                ));
            if core.translate.is_plugin_debug_logging() {
                handle.emit_event("translate:debug-log-changed");
            }
            let out = res?;
            serde_json::to_value(out).map_err(|e| e.to_string())
        }

        "backup_get_config" => {
            serde_json::to_value(core.backup.get_config()).map_err(|e| e.to_string())
        }

        "backup_save_config" => {
            #[derive(Deserialize)]
            struct Req {
                #[serde(flatten)]
                config: BackupConfig,
                #[serde(default)]
                passphrase: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let saved = core.save_backup_config(req.config, req.passphrase.as_deref())?;
            serde_json::to_value(saved).map_err(|e| e.to_string())
        }

        "backup_icloud_status" => {
            let cfg = core.backup.get_config();
            serde_json::to_value(pinclip_core::backup::icloud_status(&cfg.remote_dir))
                .map_err(|e| e.to_string())
        }

        "backup_auto_tick" => {
            serde_json::to_value(core.auto_backup_tick()).map_err(|e| e.to_string())
        }

        "backup_list_versions" => {
            serde_json::to_value(core.list_backup_versions()?).map_err(|e| e.to_string())
        }

        "backup_get_state" => {
            serde_json::to_value(core.backup_state_view()).map_err(|e| e.to_string())
        }

        "backup_run" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                passphrase: Option<String>,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let res = core.run_backup(req.passphrase.as_deref())?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }

        "backup_restore" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                passphrase: Option<String>,
                #[serde(default)]
                version: Option<String>,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let res = core.restore_backup(req.passphrase.as_deref(), req.version.as_deref())?;
            // Clipboard manager already fires clipboard:changed; push the rest so both
            // clients refresh restored preferences, shortcuts and translator plugins.
            handle.emit_event("translate:plugins-changed");
            handle.emit_event("translate:history-changed");
            handle.emit_event("shortcuts:changed");
            handle.emit_event("app:language-changed");
            handle.emit_event("app:theme-changed");
            handle.emit_event("app:motion-changed");
            handle.emit_event("app:pin-glow-changed");
            serde_json::to_value(res).map_err(|e| e.to_string())
        }

        "capture_monitor" => {
            #[derive(Deserialize, Default)]
            struct Req {
                cursor_x: Option<i32>,
                cursor_y: Option<i32>,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let info = imaging::capture_monitor_to_temp(req.cursor_x, req.cursor_y)?;
            serde_json::to_value(info).map_err(|e| e.to_string())
        }

        "crop_image_file" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
                rect: CropRect,
            }
            let req: Req = parse_payload(payload)?;
            let (cropped, png_bytes) = imaging::crop_png_file(Path::new(&req.png_path), &req.rect)?;
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let out_path = std::env::temp_dir().join(format!(
                "pinclip_crop_{}_{nanos}.png",
                std::process::id()
            ));
            fs::write(&out_path, &png_bytes).map_err(|e| format!("写入裁切 PNG 失败: {e}"))?;
            Ok(json!({
                "png_path": out_path.to_string_lossy().to_string(),
                "width": cropped.width(),
                "height": cropped.height(),
            }))
        }

        "ocr_image_file" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
                #[serde(default)]
                detailed: bool,
                #[serde(default)]
                bundled_packs_dir: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            let blocks = if req.detailed {
                ocr::recognize_png_detailed_with_pack(&png_bytes, &core.data_dir, bundled)?
            } else {
                ocr::recognize_png_text_only_with_pack(&png_bytes, &core.data_dir, bundled)?
            };
            serde_json::to_value(blocks).map_err(|e| e.to_string())
        }

        "ocr_blocks_to_table" => {
            #[derive(Deserialize)]
            struct Req {
                blocks: Vec<pinclip_core::table_ocr::TableOcrBlock>,
            }
            let req: Req = parse_payload(payload)?;
            let table = pinclip_core::table_ocr::blocks_to_table(&req.blocks);
            serde_json::to_value(table).map_err(|e| e.to_string())
        }

        "ocr_table_from_image_file" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
                #[serde(default)]
                bundled_packs_dir: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            let blocks = ocr::recognize_png_text_only_with_pack(&png_bytes, &core.data_dir, bundled)?;
            let table_blocks: Vec<pinclip_core::table_ocr::TableOcrBlock> =
                blocks.iter().map(Into::into).collect();
            let table = pinclip_core::table_ocr::blocks_to_table(&table_blocks);
            serde_json::to_value(table).map_err(|e| e.to_string())
        }

        "privacy_begin_selection" => {
            let mut state = handle.privacy_selections.lock().map_err(|_| "Privacy selection lock failed")?;
            state.next_id = state.next_id.checked_add(1).ok_or("Privacy selection ID exhausted")?;
            let id = state.next_id;
            state.scans.insert(id, Arc::new(Mutex::new(PrivacyScan::default())));
            Ok(json!(id))
        }

        "privacy_end_selection" => {
            #[derive(Deserialize)]
            struct Req { selection_id: u64 }
            let req: Req = parse_payload(payload)?;
            handle.privacy_selections.lock().map_err(|_| "Privacy selection lock failed")?
                .scans.remove(&req.selection_id);
            Ok(Value::Null)
        }

        "detect_privacy_regions" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
                #[serde(default)]
                bundled_packs_dir: Option<String>,
                #[serde(default)]
                include_text: Option<bool>,
                #[serde(default)]
                include_avatars: Option<bool>,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            let options = privacy::PrivacyDetectOptions {
                include_text: req.include_text.unwrap_or(true),
                include_avatars: req
                    .include_avatars
                    .unwrap_or_else(|| core.settings.get_all().privacy_redact_avatars),
            };
            let regions = privacy::detect_privacy_regions_with_options(
                &png_bytes,
                &core.data_dir,
                bundled,
                options,
            )?;
            serde_json::to_value(regions).map_err(|e| e.to_string())
        }

        "packs_list" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                bundled_packs_dir: Option<String>,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            serde_json::to_value(packs::list_statuses(&core.data_dir, bundled))
                .map_err(|e| e.to_string())
        }

        "pack_install" => {
            #[derive(Deserialize)]
            struct Req {
                zip_path: String,
                #[serde(default)]
                expected_id: Option<String>,
                #[serde(default)]
                bundled_packs_dir: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let expected = req
                .expected_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let installed =
                packs::install_from_zip(&core.data_dir, Path::new(&req.zip_path), expected)?;
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            let result = packs::PackInstallResult {
                installed,
                packs: packs::list_statuses(&core.data_dir, bundled),
            };
            serde_json::to_value(result).map_err(|e| e.to_string())
        }

        "pack_remove" => {
            #[derive(Deserialize)]
            struct Req {
                pack_id: String,
                #[serde(default)]
                bundled_packs_dir: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            packs::remove_user_pack(&core.data_dir, &req.pack_id)?;
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            serde_json::to_value(packs::list_statuses(&core.data_dir, bundled))
                .map_err(|e| e.to_string())
        }

        "translate_image_file" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
                provider_id: Option<String>,
                target_lang: Option<String>,
                #[serde(default)]
                bundled_packs_dir: Option<String>,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            let rgba = image::load_from_memory(&png_bytes)
                .map_err(|e| format!("解码图片失败: {e}"))?
                .to_rgba8();
            let bundled = req
                .bundled_packs_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let res = core.runtime()?.block_on(
                core.translate.translate_image_with_packs(
                    rgba,
                    png_bytes,
                    String::new(),
                    req.provider_id,
                    req.target_lang,
                    bundled,
                ),
            );
            if core.translate.is_plugin_debug_logging() {
                handle.emit_event("translate:debug-log-changed");
            }
            let result = res?;
            let out = ImageTranslateFileResult {
                png_path: req.png_path,
                image_width: result.image_width,
                image_height: result.image_height,
                provider_id: result.provider_id,
                detected_source_lang: result.detected_source_lang,
                resolved_target_lang: result.resolved_target_lang,
                fallback_from: result.fallback_from,
                blocks: result.blocks,
            };
            serde_json::to_value(out).map_err(|e| e.to_string())
        }

        "copy_image_file_to_clipboard" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            imaging::write_png_bytes_to_clipboard(&png_bytes)?;
            Ok(Value::Null)
        }

        "save_image_file_to_desktop" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            let saved = imaging::save_png_bytes_to_desktop(&png_bytes)?;
            Ok(json!(saved))
        }

        "dev_inspect_text" => {
            #[derive(Deserialize)]
            struct Req {
                text: String,
            }
            let req: Req = parse_payload(payload)?;
            Ok(json!(dev_tools::inspect_text(&req.text)))
        }

        "dev_identifier_cases" => {
            #[derive(Deserialize)]
            struct Req {
                text: String,
            }
            let req: Req = parse_payload(payload)?;
            Ok(json!(dev_tools::generate_identifier_cases(&req.text)))
        }

        "dev_diff_text" | "dev_diff_patch" => {
            #[derive(Deserialize)]
            struct Req {
                left: String,
                right: String,
                #[serde(default = "default_true")]
                semantic_json: bool,
            }
            fn default_true() -> bool {
                true
            }
            let req: Req = parse_payload(payload)?;
            if action == "dev_diff_patch" {
                Ok(Value::String(diff::diff_patch(
                    &req.left,
                    &req.right,
                    req.semantic_json,
                )?))
            } else {
                Ok(json!(diff::diff_texts(
                    &req.left,
                    &req.right,
                    req.semantic_json
                )?))
            }
        }

        "dev_generate_qr_png" => {
            #[derive(Deserialize)]
            struct Req {
                text: String,
                #[serde(default)]
                size: Option<u32>,
            }
            let req: Req = parse_payload(payload)?;
            let generated = qr_gen::generate_qr_temp_png(&req.text, req.size)?;
            Ok(json!(generated))
        }

        "recorder_status" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                helper_dir: Option<String>,
            }
            let req: Req = parse_payload(payload).unwrap_or_default();
            let helper = req
                .helper_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            Ok(json!(recorder::status(helper)))
        }

        "recorder_start" => {
            #[derive(Deserialize)]
            struct Req {
                x: i32,
                y: i32,
                width: u32,
                height: u32,
                #[serde(default = "default_mp4")]
                format: String,
                #[serde(default)]
                fps: Option<u32>,
                #[serde(default)]
                output_dir: Option<String>,
                #[serde(default)]
                scale: Option<f64>,
                #[serde(default)]
                max_edge: Option<u32>,
                #[serde(default = "default_true")]
                show_cursor: bool,
                #[serde(default)]
                helper_dir: Option<String>,
            }
            fn default_mp4() -> String {
                "mp4".to_string()
            }
            let req: Req = parse_payload(payload)?;
            let helper = req
                .helper_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(Path::new);
            let params = recorder::RecorderStartParams {
                x: req.x,
                y: req.y,
                width: req.width,
                height: req.height,
                format: req.format,
                fps: req.fps,
                output_dir: req.output_dir,
                scale: req.scale,
                max_edge: req.max_edge,
                show_cursor: req.show_cursor,
            };
            let status = recorder::start(&params, helper)?;
            Ok(json!(status))
        }

        "recorder_stop" => {
            let result = recorder::stop()?;
            Ok(json!(result))
        }

        "recorder_cancel" => {
            recorder::cancel_active();
            Ok(Value::Null)
        }

        "scroll_start" => {
            #[derive(Deserialize, Default)]
            struct Req {
                #[serde(default)]
                max_height: Option<u32>,
            }
            let req: Req = parse_payload(payload)?;
            let started = core.scroll.start(req.max_height)?;
            Ok(json!(started))
        }

        "scroll_finish" => {
            let result = core.scroll.finish(scroll_session_id(&payload)?)?;
            Ok(json!(result))
        }

        "scroll_cancel" => {
            core.scroll.cancel(scroll_session_id(&payload)?);
            Ok(Value::Null)
        }

        "detect_qr_in_image_file" => {
            #[derive(Deserialize)]
            struct Req {
                png_path: String,
            }
            let req: Req = parse_payload(payload)?;
            let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
            let payloads = ocr::detect_qr_in_png_bytes(&png_bytes)?;
            Ok(json!(payloads))
        }

        "trim_memory" => {
            core.trim_memory();
            Ok(Value::Null)
        }

        other => Err(format!("Unsupported PinClip FFI action: {other}")),
    }
}

fn default_true() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_lifecycle_and_invoke_roundtrip() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_ffi_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let mut err_ptr: *mut c_char = std::ptr::null_mut();

        let handle = unsafe { pinclip_create(c_dir.as_ptr(), &mut err_ptr) };
        assert!(!handle.is_null(), "handle creation should succeed");
        assert!(err_ptr.is_null());

        let action = CString::new("get_shortcuts").unwrap();
        let empty = CString::new("{}").unwrap();
        let resp_ptr = unsafe { pinclip_invoke(handle, action.as_ptr(), empty.as_ptr()) };
        assert!(!resp_ptr.is_null());

        let resp_str = unsafe { CStr::from_ptr(resp_ptr) }
            .to_str()
            .unwrap()
            .to_string();
        unsafe { pinclip_string_free(resp_ptr) };

        let parsed: Value = serde_json::from_str(&resp_str).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["data"]["clipboard"], "Alt+V");

        let trim_action = CString::new("trim_memory").unwrap();
        let trim_resp_ptr = unsafe { pinclip_invoke(handle, trim_action.as_ptr(), empty.as_ptr()) };
        assert!(!trim_resp_ptr.is_null());
        let trim_resp_str = unsafe { CStr::from_ptr(trim_resp_ptr) }
            .to_str()
            .unwrap()
            .to_string();
        unsafe { pinclip_string_free(trim_resp_ptr) };
        let trim_parsed: Value = serde_json::from_str(&trim_resp_str).unwrap();
        assert_eq!(trim_parsed["ok"], true);

        let dev_action = CString::new("dev_identifier_cases").unwrap();
        let dev_payload = CString::new(r#"{"text":"Order timeout cancel"}"#).unwrap();
        let dev_ptr = unsafe { pinclip_invoke(handle, dev_action.as_ptr(), dev_payload.as_ptr()) };
        assert!(!dev_ptr.is_null());
        let dev_str = unsafe { CStr::from_ptr(dev_ptr) }.to_str().unwrap().to_string();
        unsafe { pinclip_string_free(dev_ptr) };
        let dev_parsed: Value = serde_json::from_str(&dev_str).unwrap();
        assert_eq!(dev_parsed["ok"], true);
        assert_eq!(dev_parsed["data"][0]["value"], "orderTimeoutCancel");

        let invoke = |command: &str, payload: Value| {
            let action = CString::new(command).unwrap();
            let input = CString::new(payload.to_string()).unwrap();
            let ptr = unsafe { pinclip_invoke(handle, action.as_ptr(), input.as_ptr()) };
            let result: Value =
                serde_json::from_slice(unsafe { CStr::from_ptr(ptr).to_bytes() }).unwrap();
            unsafe { pinclip_string_free(ptr) };
            result
        };
        let prefix = "same\n".repeat(25_000);
        let request = json!({"left": format!("{prefix}old"), "right": format!("{prefix}new")});
        let preview = invoke("dev_diff_text", request.clone());
        assert_eq!(preview["ok"], true);
        assert_eq!(preview["data"]["unchanged_lines"], 25_000);
        assert_eq!(preview["data"]["truncated"], false);
        assert!(preview["data"].get("unified_patch").is_none());
        assert!(preview.to_string().len() < 2048);
        let patch = invoke("dev_diff_patch", request);
        assert!(patch["data"].as_str().unwrap().ends_with("-old\n+new"));
        let qr_error = invoke("dev_generate_qr_png", json!({"text": "x".repeat(2001)}));
        assert_eq!(qr_error["error"], "qr_too_long");

        // Scrolling screenshot FFI roundtrip + R-06 per-handle/session isolation + R-07 bounds validation
        let scroll_start = invoke("scroll_start", json!({"max_height": 2000}));
        assert_eq!(scroll_start["ok"], true);
        let sid1 = scroll_start["data"]["session_id"].as_u64().unwrap();
        let bgra = vec![200u8; 64 * 64 * 4];

        // R-07: undersized stride & short buffer_len rejected before slice construction
        let bad_stride_ptr = unsafe {
            pinclip_scroll_push_bgra_v2(
                handle,
                sid1,
                bgra.as_ptr(),
                bgra.len(),
                64,
                64,
                60 * 4,
                false,
            )
        };
        let bad_stride: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(bad_stride_ptr).to_bytes() }).unwrap();
        unsafe { pinclip_string_free(bad_stride_ptr) };
        assert_eq!(bad_stride["ok"], false);

        let bad_len_ptr = unsafe {
            pinclip_scroll_push_bgra_v2(
                handle,
                sid1,
                bgra.as_ptr(),
                bgra.len() - 1,
                64,
                64,
                64 * 4,
                false,
            )
        };
        let bad_len: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(bad_len_ptr).to_bytes() }).unwrap();
        unsafe { pinclip_string_free(bad_len_ptr) };
        assert_eq!(bad_len["ok"], false);

        let push_ptr = unsafe {
            pinclip_scroll_push_bgra_v2(
                handle,
                sid1,
                bgra.as_ptr(),
                bgra.len(),
                64,
                64,
                64 * 4,
                true,
            )
        };
        let push_val: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(push_ptr).to_bytes() }).unwrap();
        unsafe { pinclip_string_free(push_ptr) };
        assert_eq!(push_val["ok"], true);
        assert_eq!(push_val["data"]["status"], "initialized");
        assert_eq!(push_val["data"]["height"], 64);

        // R-06: destroying an independent handle B must NOT cancel handle A's session!
        let dir_b = std::env::temp_dir().join(format!(
            "pinclip_ffi_test_b_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let c_dir_b = CString::new(dir_b.to_string_lossy().as_ref()).unwrap();
        let mut err_b: *mut c_char = std::ptr::null_mut();
        let handle_b = unsafe { pinclip_create(c_dir_b.as_ptr(), &mut err_b) };
        assert!(!handle_b.is_null());
        unsafe { pinclip_destroy(handle_b) };
        let _ = fs::remove_dir_all(dir_b);

        // Handle A must still accept frames & finish cleanly!
        let push2_ptr = unsafe {
            pinclip_scroll_push_bgra_v2(
                handle,
                sid1,
                bgra.as_ptr(),
                bgra.len(),
                64,
                64,
                64 * 4,
                false,
            )
        };
        let push2_val: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(push2_ptr).to_bytes() }).unwrap();
        unsafe { pinclip_string_free(push2_ptr) };
        assert_eq!(push2_val["ok"], true);

        // Starting session 2 isolates stale session 1 cancel/finish/push calls
        let scroll_start2 = invoke("scroll_start", json!({"max_height": 2000}));
        let sid2 = scroll_start2["data"]["session_id"].as_u64().unwrap();
        assert_ne!(sid1, sid2);
        let stale_cancel = invoke("scroll_cancel", json!({"session_id": sid1}));
        assert_eq!(stale_cancel["ok"], true);
        let stale_finish = invoke("scroll_finish", json!({"session_id": sid1}));
        assert_eq!(stale_finish["ok"], false);
        assert_eq!(stale_finish["error"], "scroll_session_stale");

        let push_s2_ptr = unsafe {
            pinclip_scroll_push_bgra_v2(
                handle,
                sid2,
                bgra.as_ptr(),
                bgra.len(),
                64,
                64,
                64 * 4,
                false,
            )
        };
        let push_s2: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(push_s2_ptr).to_bytes() }).unwrap();
        unsafe { pinclip_string_free(push_s2_ptr) };
        assert_eq!(push_s2["ok"], true);

        // Invalid payload types must NOT fall back to default and cancel/consume active session!
        let bad_cancel = invoke("scroll_cancel", json!({"session_id": "invalid"}));
        assert_eq!(bad_cancel["ok"], false);
        let bad_finish = invoke("scroll_finish", json!({"session_id": "invalid"}));
        assert_eq!(bad_finish["ok"], false);

        for invalid in [
            json!({"session_id": null}),
            json!({"sessionId": sid1}),
            json!(null),
        ] {
            assert_eq!(invoke("scroll_cancel", invalid.clone())["ok"], false);
            assert_eq!(invoke("scroll_finish", invalid)["ok"], false);
        }
        assert_eq!(scroll_session_id(&json!({})), Ok(None));

        // Active session 2 must still be intact and export cleanly.
        let scroll_fin = invoke("scroll_finish", json!({"session_id": sid2}));
        assert_eq!(scroll_fin["ok"], true);
        let scroll_png = scroll_fin["data"]["png_path"].as_str().unwrap();
        assert!(Path::new(scroll_png).is_file());
        let _ = fs::remove_file(scroll_png);

        unsafe { pinclip_destroy(handle) };
        let _ = fs::remove_dir_all(dir);
    }
}
