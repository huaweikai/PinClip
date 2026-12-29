use pinclip_core::clipboard::{paste, ClipQuery};
use pinclip_core::PinClipCore;
use serde::Deserialize;
use serde_json::{json, Value};

use super::{default_true, parse_payload};

pub(super) fn clipboard_list(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    let query: ClipQuery = parse_payload(payload).unwrap_or_default();
    let items = core.clipboard.list(&query)?;
    serde_json::to_value(items).map_err(|e| e.to_string())
}

pub(super) fn clipboard_list_known_apps(core: &PinClipCore) -> Result<Value, String> {
    let apps = core.clipboard.list_known_apps()?;
    serde_json::to_value(apps).map_err(|e| e.to_string())
}

#[cfg(target_os = "macos")]
pub(super) fn clipboard_note_app_deactivation(
    core: &PinClipCore,
    payload: Value,
) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Deactivation {
        id: String,
        name: String,
        change_count: i64,
    }
    let event: Deactivation = parse_payload(payload)?;
    let source = pinclip_core::clipboard::SourceApp {
        id: event.id,
        name: event.name,
    };
    core.clipboard
        .note_app_deactivation(&source, event.change_count);
    Ok(serde_json::Value::Null)
}

pub(super) fn paste_stack_state(core: &PinClipCore) -> Result<Value, String> {
    let snap = core.clipboard.paste_stack_state()?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_start(core: &PinClipCore) -> Result<Value, String> {
    let snap = core.clipboard.paste_stack_start()?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_stop(core: &PinClipCore) -> Result<Value, String> {
    let snap = core.clipboard.paste_stack_stop()?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_set_recording(
    core: &PinClipCore,
    payload: Value,
) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        recording: bool,
    }
    let req: Req = parse_payload(payload)?;
    let snap = core.clipboard.paste_stack_set_recording(req.recording)?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_set_order(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        order: pinclip_core::clipboard::PasteStackOrder,
    }
    let req: Req = parse_payload(payload)?;
    let snap = core.clipboard.paste_stack_set_order(req.order)?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_enqueue(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        id: i64,
    }
    let req: Req = parse_payload(payload)?;
    let snap = core.clipboard.paste_stack_enqueue_item(req.id)?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_skip(core: &PinClipCore) -> Result<Value, String> {
    let snap = core.clipboard.paste_stack_skip()?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_clear(core: &PinClipCore) -> Result<Value, String> {
    let snap = core.clipboard.paste_stack_clear()?;
    serde_json::to_value(snap).map_err(|e| e.to_string())
}

pub(super) fn paste_stack_paste_next(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        #[serde(default = "default_true")]
        auto_paste: bool,
    }
    let req: Req = parse_payload(payload).unwrap_or_default();
    let res = core.clipboard.paste_stack_paste_next(req.auto_paste)?;
    serde_json::to_value(res).map_err(|e| e.to_string())
}

pub(super) fn clipboard_get_content(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        id: i64,
    }
    let req: Req = parse_payload(payload)?;
    let content = core.clipboard.get_item_content(req.id)?;
    Ok(json!(content))
}

pub(super) fn clipboard_capture_frontmost() -> Result<Value, String> {
    paste::capture_frontmost_app();
    Ok(Value::Null)
}

pub(super) fn clipboard_restore_previous() -> Result<Value, String> {
    paste::restore_previous_app();
    Ok(Value::Null)
}

pub(super) fn clipboard_copy_item(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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

pub(super) fn clipboard_copy_text(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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

pub(super) fn clipboard_copy_file_paths(
    core: &PinClipCore,
    payload: Value,
) -> Result<Value, String> {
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

pub(super) fn clipboard_update_snippet(
    core: &PinClipCore,
    payload: Value,
) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        id: i64,
        #[serde(default)]
        note: Option<String>,
        #[serde(default)]
        content: Option<String>,
    }
    let req: Req = parse_payload(payload)?;
    let updated =
        core.clipboard
            .update_snippet(req.id, req.note.as_deref(), req.content.as_deref())?;
    serde_json::to_value(updated).map_err(|e| e.to_string())
}

pub(super) fn clipboard_toggle_pin(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        id: i64,
    }
    let req: Req = parse_payload(payload)?;
    let pinned = core.clipboard.toggle_pin(req.id)?;
    Ok(json!(pinned))
}

pub(super) fn clipboard_delete(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct Req {
        id: i64,
    }
    let req: Req = parse_payload(payload)?;
    core.clipboard.delete(req.id)?;
    Ok(Value::Null)
}

pub(super) fn clipboard_clear_unpinned(core: &PinClipCore) -> Result<Value, String> {
    core.clipboard.clear_unpinned()?;
    Ok(Value::Null)
}

pub(super) fn capture_selected_text(core: &PinClipCore) -> Result<Value, String> {
    let selected = paste::capture_selected_text(&core.clipboard);
    Ok(json!(selected))
}
