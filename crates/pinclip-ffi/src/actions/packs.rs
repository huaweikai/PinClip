use std::path::Path;

use pinclip_core::packs;
use pinclip_core::PinClipCore;
use serde::Deserialize;
use serde_json::Value;

use super::parse_payload;

pub(super) fn packs_list(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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
    serde_json::to_value(packs::list_statuses(&core.data_dir, bundled)).map_err(|e| e.to_string())
}

pub(super) fn pack_install(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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
    let installed = packs::install_from_zip(&core.data_dir, Path::new(&req.zip_path), expected)?;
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

pub(super) fn pack_remove(core: &PinClipCore, payload: Value) -> Result<Value, String> {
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
    serde_json::to_value(packs::list_statuses(&core.data_dir, bundled)).map_err(|e| e.to_string())
}
