use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex};

use pinclip_core::privacy;
use pinclip_core::privacy_scan::PrivacyScan;
use pinclip_core::PinClipCore;
use serde::Deserialize;
use serde_json::{json, Value};

use super::parse_payload;
use crate::PinClipHandle;

pub(super) fn privacy_begin_selection(handle: &PinClipHandle) -> Result<Value, String> {
    let mut state = handle
        .privacy_selections
        .lock()
        .map_err(|_| "Privacy selection lock failed")?;
    state.next_id = state
        .next_id
        .checked_add(1)
        .ok_or("Privacy selection ID exhausted")?;
    let id = state.next_id;
    state
        .scans
        .insert(id, Arc::new(Mutex::new(PrivacyScan::default())));
    Ok(json!(id))
}

pub(super) fn privacy_end_selection(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        selection_id: u64,
    }
    let req: Req = parse_payload(payload)?;
    handle
        .privacy_selections
        .lock()
        .map_err(|_| "Privacy selection lock failed")?
        .scans
        .remove(&req.selection_id);
    Ok(Value::Null)
}

pub(super) fn detect_privacy_regions(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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
    let regions =
        privacy::detect_privacy_regions_with_options(&png_bytes, &core.data_dir, bundled, options)?;
    serde_json::to_value(regions).map_err(|e| e.to_string())
}
