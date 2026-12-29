use pinclip_core::settings::{AppSettings, ClipboardSettings};
use pinclip_core::shortcuts::ShortcutConfig;
use pinclip_core::PinClipCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::parse_payload;
use crate::PinClipHandle;

#[derive(Serialize)]
struct AppSettingsSnapshot {
    #[serde(flatten)]
    settings: AppSettings,
    resolved_locale: &'static str,
}

pub(super) fn get_data_dir(core: &PinClipCore) -> Result<Value, String> {
    Ok(json!(core.data_dir.to_string_lossy().to_string()))
}

pub(super) fn get_app_settings(core: &PinClipCore) -> Result<Value, String> {
    let snapshot = AppSettingsSnapshot {
        settings: core.settings.get_all(),
        resolved_locale: core.settings.resolved_locale(),
    };
    serde_json::to_value(snapshot).map_err(|e| e.to_string())
}

pub(super) fn set_language(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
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

pub(super) fn set_theme(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        theme: String,
    }
    let req: Req = parse_payload(payload)?;
    let saved = core.settings.set_theme(&req.theme)?;
    handle.emit_event("app:theme-changed");
    Ok(json!(saved))
}

pub(super) fn set_motion_level(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        motion_level: String,
    }
    let req: Req = parse_payload(payload)?;
    let saved = core.settings.set_motion_level(&req.motion_level)?;
    handle.emit_event("app:motion-changed");
    Ok(json!(saved))
}

pub(super) fn set_pin_focus_glow(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        enabled: bool,
    }
    let req: Req = parse_payload(payload)?;
    let saved = core.settings.set_pin_focus_glow(req.enabled)?;
    handle.emit_event("app:pin-glow-changed");
    Ok(json!(saved))
}

pub(super) fn set_privacy_redact_avatars(
    handle: &PinClipHandle,
    payload: Value,
) -> Result<Value, String> {
    let core = &handle.core;
    #[derive(Deserialize)]
    struct Req {
        enabled: bool,
    }
    let req: Req = parse_payload(payload)?;
    let saved = core.settings.set_privacy_redact_avatars(req.enabled)?;
    handle.emit_event("app:privacy-avatars-changed");
    Ok(json!(saved))
}

pub(super) fn save_clipboard_settings(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    let req: ClipboardSettings = parse_payload(payload)?;
    let saved = core.settings.set_clipboard_settings(req)?;
    let _ = core.clipboard.apply_settings(&saved)?;
    serde_json::to_value(saved).map_err(|e| e.to_string())
}

pub(super) fn get_system_permissions(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        #[serde(default)]
        prompt_accessibility: bool,
        #[serde(default)]
        prompt_screen: bool,
    }
    let req: Req = parse_payload(payload).unwrap_or_default();
    let status = core.system_permissions(req.prompt_accessibility, req.prompt_screen);
    serde_json::to_value(status).map_err(|e| e.to_string())
}

pub(super) fn get_shortcuts(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.shortcuts.get()).map_err(|e| e.to_string())
}

pub(super) fn save_shortcuts(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
    let cfg: ShortcutConfig = parse_payload(payload)?;
    let saved = core.shortcuts.update(cfg)?;
    handle.emit_event("shortcuts:changed");
    serde_json::to_value(saved).map_err(|e| e.to_string())
}

pub(super) fn reset_shortcuts(handle: &PinClipHandle) -> Result<Value, String> {
    let core = &handle.core;
    let saved = core.shortcuts.reset()?;
    handle.emit_event("shortcuts:changed");
    serde_json::to_value(saved).map_err(|e| e.to_string())
}

pub(super) fn trim_memory(core: &PinClipCore) -> Result<Value, String> {
    core.trim_memory();
    Ok(Value::Null)
}
