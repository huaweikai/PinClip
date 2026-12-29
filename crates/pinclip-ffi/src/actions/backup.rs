use pinclip_core::backup::BackupConfig;
use pinclip_core::PinClipCore;
use serde::Deserialize;
use serde_json::Value;

use super::parse_payload;
use crate::PinClipHandle;

pub(super) fn backup_get_config(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.backup.get_config()).map_err(|e| e.to_string())
}

pub(super) fn backup_save_config(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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

pub(super) fn backup_icloud_status(core: &PinClipCore) -> Result<Value, String> {
    let cfg = core.backup.get_config();
    serde_json::to_value(pinclip_core::backup::icloud_status(&cfg.remote_dir))
        .map_err(|e| e.to_string())
}

pub(super) fn backup_auto_tick(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.auto_backup_tick()).map_err(|e| e.to_string())
}

pub(super) fn backup_list_versions(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.list_backup_versions()?).map_err(|e| e.to_string())
}

pub(super) fn backup_get_state(core: &PinClipCore) -> Result<Value, String> {
    serde_json::to_value(core.backup_state_view()).map_err(|e| e.to_string())
}

pub(super) fn backup_run(core: &PinClipCore, payload: Value) -> Result<Value, String> {
    #[derive(Deserialize, Default)]
    struct Req {
        #[serde(default)]
        passphrase: Option<String>,
    }
    let req: Req = parse_payload(payload).unwrap_or_default();
    let res = core.run_backup(req.passphrase.as_deref())?;
    serde_json::to_value(res).map_err(|e| e.to_string())
}

pub(super) fn backup_restore(handle: &PinClipHandle, payload: Value) -> Result<Value, String> {
    let core = &handle.core;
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
