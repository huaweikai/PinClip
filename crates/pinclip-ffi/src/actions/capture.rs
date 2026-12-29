use std::fs;
use std::path::Path;

use pinclip_core::imaging::{self, CropRect};
use pinclip_core::translate::ocr;
use pinclip_core::PinClipCore;
use serde::Deserialize;
use serde_json::{json, Value};

use super::parse_payload;

// Legacy callers pass an empty object. A malformed non-empty request must
// never become an unconditional operation on the current capture.
pub(crate) fn scroll_session_id(payload: &Value) -> Result<Option<u64>, String> {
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

pub(super) fn capture_monitor(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        cursor_x: Option<i32>,
        cursor_y: Option<i32>,
    }
    let req: Req = parse_payload(payload).unwrap_or_default();
    let info = imaging::capture_monitor_to_temp(req.cursor_x, req.cursor_y)?;
    serde_json::to_value(info).map_err(|e| e.to_string())
}

pub(super) fn crop_image_file(payload: Value) -> Result<Value, String> {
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
    let out_path =
        std::env::temp_dir().join(format!("pinclip_crop_{}_{nanos}.png", std::process::id()));
    fs::write(&out_path, &png_bytes).map_err(|e| format!("写入裁切 PNG 失败: {e}"))?;
    Ok(json!({
        "png_path": out_path.to_string_lossy().to_string(),
        "width": cropped.width(),
        "height": cropped.height(),
    }))
}

pub(super) fn ocr_image_file(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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

pub(super) fn ocr_blocks_to_table(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        blocks: Vec<pinclip_core::table_ocr::TableOcrBlock>,
    }
    let req: Req = parse_payload(payload)?;
    let table = pinclip_core::table_ocr::blocks_to_table(&req.blocks);
    serde_json::to_value(table).map_err(|e| e.to_string())
}

pub(super) fn ocr_table_from_image_file(
    core: &PinClipCore,
    payload: Value,
) -> Result<Value, String> {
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

pub(super) fn copy_image_file_to_clipboard(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        png_path: String,
    }
    let req: Req = parse_payload(payload)?;
    let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
    imaging::write_png_bytes_to_clipboard(&png_bytes)?;
    Ok(Value::Null)
}

pub(super) fn save_image_file_to_desktop(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        png_path: String,
    }
    let req: Req = parse_payload(payload)?;
    let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
    let saved = imaging::save_png_bytes_to_desktop(&png_bytes)?;
    Ok(json!(saved))
}

pub(super) fn scroll_start(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        #[serde(default)]
        max_height: Option<u32>,
    }
    let req: Req = parse_payload(payload)?;
    let started = core.scroll.start(req.max_height)?;
    Ok(json!(started))
}

pub(super) fn scroll_finish(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    let result = core.scroll.finish(scroll_session_id(&payload)?)?;
    Ok(json!(result))
}

pub(super) fn scroll_cancel(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    core.scroll.cancel(scroll_session_id(&payload)?);
    Ok(Value::Null)
}

pub(super) fn detect_qr_in_image_file(payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        png_path: String,
    }
    let req: Req = parse_payload(payload)?;
    let png_bytes = fs::read(&req.png_path).map_err(|e| format!("读取图片失败: {e}"))?;
    let payloads = ocr::detect_qr_in_png_bytes(&png_bytes)?;
    Ok(json!(payloads))
}
