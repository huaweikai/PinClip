mod actions;

use std::collections::HashMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use pinclip_core::privacy;
use pinclip_core::privacy_scan::{PrivacyImage, PrivacyScan};
use pinclip_core::recorder;
use pinclip_core::scroll_stitch::MIN_CAPTURE_DIM;
use pinclip_core::{default_data_dir, PinClipCore};
use serde::Serialize;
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
        actions::dispatch(handle, &action, payload)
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::actions::capture::scroll_session_id;
    use std::fs;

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
