use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

use pinclip_core::translate::{
    GlossaryEntry, MultiTranslateRequest, TranslateRequest, TranslatedBlock,
};
use pinclip_core::PinClipCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::parse_payload;
use crate::{emit_to_slot, PinClipHandle};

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

pub(super) fn list_translator_plugins(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.translate.list_plugins()).map_err(|e| e.to_string())
}

pub(super) fn translate_set_plugin_enabled(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn translate_set_plugin_default(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        id: String,
    }
    let req: Req = parse_payload(payload)?;
    let list = core.translate.set_plugin_default(&req.id)?;
    handle.emit_event("translate:plugins-changed");
    serde_json::to_value(list).map_err(|e| e.to_string())
}

pub(super) fn translate_move_plugin(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn translate_save_plugin_config(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn translate_install_custom_plugin(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        spec_json: String,
    }
    let req: Req = parse_payload(payload)?;
    let list = core.translate.install_custom_plugin(&req.spec_json)?;
    handle.emit_event("translate:plugins-changed");
    serde_json::to_value(list).map_err(|e| e.to_string())
}

pub(super) fn translate_delete_custom_plugin(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        id: String,
    }
    let req: Req = parse_payload(payload)?;
    let list = core.translate.delete_custom_plugin(&req.id)?;
    handle.emit_event("translate:plugins-changed");
    serde_json::to_value(list).map_err(|e| e.to_string())
}

pub(super) fn translate_reload_plugins(handle: &PinClipHandle) -> Result<Value, String> {
    let core = &handle.core;
    let list = core.translate.reload_custom_plugins()?;
    handle.emit_event("translate:plugins-changed");
    serde_json::to_value(list).map_err(|e| e.to_string())
}

pub(super) fn translate_get_plugins_dir(core: &PinClipCore) -> Result<Value, String> {
    Ok(json!(core.translate.plugins_dir_string()))
}

pub(super) fn translate_debug_log_state(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.translate.plugin_debug_log_state()).map_err(|e| e.to_string())
}

pub(super) fn translate_set_debug_logging(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        enabled: bool,
    }
    let req: Req = parse_payload(payload)?;
    let state = core.translate.set_plugin_debug_logging(req.enabled);
    handle.emit_event("translate:debug-log-changed");
    serde_json::to_value(state).map_err(|e| e.to_string())
}

pub(super) fn translate_clear_debug_logs(handle: &PinClipHandle) -> Result<Value, String> {
    let core = &handle.core;
    let state = core.translate.clear_plugin_debug_logs();
    handle.emit_event("translate:debug-log-changed");
    serde_json::to_value(state).map_err(|e| e.to_string())
}

pub(super) fn translate_history_list(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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

pub(super) fn translate_history_toggle_star(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        id: i64,
    }
    let req: Req = parse_payload(payload)?;
    let starred = core.translate.history_toggle_star(req.id)?;
    handle.emit_event("translate:history-changed");
    Ok(json!(starred))
}

pub(super) fn translate_history_delete(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        id: i64,
    }
    let req: Req = parse_payload(payload)?;
    core.translate.history_delete(req.id)?;
    handle.emit_event("translate:history-changed");
    Ok(Value::Null)
}

pub(super) fn translate_history_clear(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn translate_history_export(
    core: &PinClipCore,
    payload: Value,
) -> Result<Value, String> {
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

pub(super) fn translate_glossary_list(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.translate.list_glossary()).map_err(|e| e.to_string())
}

pub(super) fn translate_glossary_save(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        entries: Vec<GlossaryEntry>,
    }
    let req: Req = parse_payload(payload)?;
    let saved = core.translate.save_glossary(req.entries)?;
    serde_json::to_value(saved).map_err(|e| e.to_string())
}

pub(super) fn translate_text(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
    let req: TranslateRequest = parse_payload(payload)?;
    let res = core.runtime()?.block_on(core.translate.translate(req));
    if core.translate.is_plugin_debug_logging() {
        handle.emit_event("translate:debug-log-changed");
    }
    let resp = res?;
    handle.emit_event("translate:history-changed");
    serde_json::to_value(resp).map_err(|e| e.to_string())
}

pub(super) fn translate_text_multi(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    let req: MultiTranslateRequest = parse_payload(payload)?;
    let res = core
        .runtime()?
        .block_on(core.translate.translate_multi(req));
    if core.translate.is_plugin_debug_logging() {
        handle.emit_event("translate:debug-log-changed");
    }
    let resp = res?;
    handle.emit_event("translate:history-changed");
    serde_json::to_value(resp).map_err(|e| e.to_string())
}

pub(super) fn translate_stream_start(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn translate_stream_state(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        #[serde(default)]
        job_id: Option<u64>,
    }
    let req: Req = parse_payload(payload).unwrap_or_default();
    let state = core.translate.stream_state(req.job_id);
    serde_json::to_value(state).map_err(|e| e.to_string())
}

pub(super) fn translate_stream_cancel(core: &PinClipCore) -> Result<Value, String> {
    core.translate.cancel_stream();
    Ok(Value::Null)
}

pub(super) fn translate_test_provider(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn translate_retranslate_blocks(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        blocks: Vec<TranslatedBlock>,
        provider_id: Option<String>,
        target_lang: Option<String>,
    }
    let req: Req = parse_payload(payload)?;
    let res = core.runtime()?.block_on(core.translate.retranslate_blocks(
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

pub(super) fn translate_image_file(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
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
    let res = core
        .runtime()?
        .block_on(core.translate.translate_image_with_packs(
            rgba,
            png_bytes,
            String::new(),
            req.provider_id,
            req.target_lang,
            bundled,
        ));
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
