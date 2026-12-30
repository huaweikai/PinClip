use std::path::{Path, PathBuf};

use crate::ort_runtime;
use crate::packs::{self, PackManifest, PackSpec, ResolvedPack};

pub const PACK_ID: &str = "privacy-ner";
pub const PACK_ABI: u32 = 1;
pub const MODEL_FILE: &str = "model/model_int8.onnx";
pub const TOKENIZER_FILE: &str = "model/tokenizer.json";
pub const LABELS_FILE: &str = "model/labels.json";
/// Optional cross-platform OpenCV YuNet face detector bundled inside `privacy-ner`.
pub const FACE_MODEL_FILE: &str = "model/face_yunet.onnx";
const DEFAULT_THRESHOLD: f32 = 0.8;
const DEFAULT_FACE_THRESHOLD: f32 = 0.72;

pub const fn runtime_library_rel_path() -> &'static str {
    ort_runtime::runtime_library_rel_path()
}

pub fn runtime_library_path(pack_dir: &Path) -> PathBuf {
    ort_runtime::runtime_library_path(pack_dir)
}

pub fn threshold(manifest: &PackManifest) -> f32 {
    manifest
        .config
        .get("threshold")
        .and_then(|v| v.as_f64())
        .map(|v| v as f32)
        .filter(|v| v.is_finite() && *v > 0.0 && *v <= 1.0)
        .unwrap_or(DEFAULT_THRESHOLD)
}

pub fn face_threshold(manifest: &PackManifest) -> f32 {
    manifest
        .config
        .get("face_threshold")
        .and_then(|v| v.as_f64())
        .map(|v| v as f32)
        .filter(|v| v.is_finite() && *v > 0.0 && *v <= 1.0)
        .unwrap_or(DEFAULT_FACE_THRESHOLD)
}

fn validate_config(config: &serde_json::Value) -> Result<(), String> {
    if let Some(raw) = config.get("threshold") {
        let Some(v) = raw.as_f64() else {
            return Err("能力包阈值配置非法".to_string());
        };
        if !v.is_finite() || v <= 0.0 || v > 1.0 {
            return Err(format!("能力包阈值超出有效范围 (0, 1]: {v}"));
        }
    }
    Ok(())
}

fn validate_dir(dir: &Path, _manifest: &PackManifest) -> Result<(), String> {
    for rel in [MODEL_FILE, TOKENIZER_FILE, LABELS_FILE] {
        if !dir.join(rel).is_file() {
            return Err(format!("能力包缺少模型文件: {rel}"));
        }
    }
    let lib = runtime_library_path(dir);
    if !lib.is_file() {
        return Err(format!("能力包缺少 ONNX Runtime 运行库: {}", lib.display()));
    }
    Ok(())
}

fn on_before_change() {
    crate::pack_worker::shutdown_worker();
    crate::privacy_ner::unload_engine();
    crate::privacy_face_onnx::unload_engine();
}

pub const SPEC: PackSpec = PackSpec {
    id: PACK_ID,
    abi: PACK_ABI,
    kind: "inprocess",
    allow_any_platform: false,
    required_files: &[MODEL_FILE, TOKENIZER_FILE, LABELS_FILE],
    validate_config,
    validate_dir,
    on_before_change,
};

/// Picks the user-installed privacy-ner pack first, then the bundled pack inside `bundled_packs_dir`.
pub fn resolve_pack(data_dir: &Path, bundled_packs_dir: Option<&Path>) -> Option<ResolvedPack> {
    packs::resolve_pack(PACK_ID, data_dir, bundled_packs_dir)
}

/// Keeps older NER packs usable while resolving YuNet from a pack that includes it.
pub(crate) fn resolve_face_pack(
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Option<ResolvedPack> {
    packs::resolve_pack_matching(PACK_ID, data_dir, bundled_packs_dir, |pack| {
        pack.dir.join(FACE_MODEL_FILE).is_file()
    })
}
