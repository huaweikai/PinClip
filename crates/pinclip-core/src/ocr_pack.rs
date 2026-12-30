use std::path::Path;

use crate::ort_runtime;
use crate::packs::{self, PackManifest, PackSpec, ResolvedPack};

pub const PACK_ID: &str = "ocr-ppocr";
pub const PACK_ABI: u32 = 1;
pub const DET_MODEL_FILE: &str = "model/det.onnx";
pub const REC_MODEL_FILE: &str = "model/rec.onnx";
pub const DICT_FILE: &str = "model/dict.txt";

const DEFAULT_DET_THRESH: f32 = 0.30;
const DEFAULT_BOX_THRESH: f32 = 0.55;
const DEFAULT_UNCLIP_RATIO: f32 = 1.55;
const DEFAULT_REC_SCORE_THRESH: f32 = 0.50;

pub struct OcrPackConfig {
    pub det_thresh: f32,
    pub box_thresh: f32,
    pub unclip_ratio: f32,
    pub rec_score_thresh: f32,
}

pub fn parse_config(manifest: &PackManifest) -> OcrPackConfig {
    let read_f32 = |key: &str, default: f32, min: f32, max: f32| -> f32 {
        manifest
            .config
            .get(key)
            .and_then(|v| v.as_f64())
            .map(|v| v as f32)
            .filter(|v| v.is_finite() && *v >= min && *v <= max)
            .unwrap_or(default)
    };
    OcrPackConfig {
        det_thresh: read_f32("det_thresh", DEFAULT_DET_THRESH, 0.05, 0.95),
        box_thresh: read_f32("box_thresh", DEFAULT_BOX_THRESH, 0.10, 0.99),
        unclip_ratio: read_f32("unclip_ratio", DEFAULT_UNCLIP_RATIO, 1.0, 3.0),
        rec_score_thresh: read_f32("rec_score_thresh", DEFAULT_REC_SCORE_THRESH, 0.05, 0.99),
    }
}

fn validate_range(config: &serde_json::Value, key: &str, min: f64, max: f64) -> Result<(), String> {
    if let Some(raw) = config.get(key) {
        let Some(v) = raw.as_f64() else {
            return Err(format!("OCR 能力包配置 {key} 非法"));
        };
        if !v.is_finite() || v < min || v > max {
            return Err(format!("OCR 能力包配置 {key} 超出范围 [{min}, {max}]: {v}"));
        }
    }
    Ok(())
}

fn validate_config(config: &serde_json::Value) -> Result<(), String> {
    validate_range(config, "det_thresh", 0.05, 0.95)?;
    validate_range(config, "box_thresh", 0.10, 0.99)?;
    validate_range(config, "unclip_ratio", 1.0, 3.0)?;
    validate_range(config, "rec_score_thresh", 0.05, 0.99)?;
    Ok(())
}

fn validate_dir(dir: &Path, _manifest: &PackManifest) -> Result<(), String> {
    for rel in [DET_MODEL_FILE, REC_MODEL_FILE, DICT_FILE] {
        if !dir.join(rel).is_file() {
            return Err(format!("能力包缺少 OCR 模型文件: {rel}"));
        }
    }
    let lib = ort_runtime::runtime_library_path(dir);
    if !lib.is_file() {
        return Err(format!("能力包缺少 ONNX Runtime 运行库: {}", lib.display()));
    }
    Ok(())
}

fn on_before_change() {
    crate::pack_worker::shutdown_worker();
    crate::ocr_onnx::unload_engine();
}

pub const SPEC: PackSpec = PackSpec {
    id: PACK_ID,
    abi: PACK_ABI,
    kind: "inprocess",
    allow_any_platform: false,
    required_files: &[DET_MODEL_FILE, REC_MODEL_FILE, DICT_FILE],
    validate_config,
    validate_dir,
    on_before_change,
};

/// Picks the user-installed `ocr-ppocr` pack first, then the bundled pack inside `bundled_packs_dir`.
pub fn resolve_pack(data_dir: &Path, bundled_packs_dir: Option<&Path>) -> Option<ResolvedPack> {
    packs::resolve_pack(PACK_ID, data_dir, bundled_packs_dir)
}
