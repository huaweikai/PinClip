use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;

use crate::ort_runtime;
use crate::packs::ResolvedPack;
use crate::privacy_scan::PrivacyImage;
use crate::privacy::{PrivacyKind, PrivacyRegion};
use crate::privacy_pack::{self, FACE_MODEL_FILE};

const INPUT_SIZE: usize = 640;
const NMS_IOU_THRESHOLD: f32 = 0.30;
const IDLE_UNLOAD_SECS: u64 = 60;

struct LoadedFaceDetector {
    version: String,
    dir: PathBuf,
    session: Session,
    input_name: String,
    threshold: f32,
}

struct EngineState {
    loaded: Option<LoadedFaceDetector>,
    last_used: Instant,
    reaper_running: bool,
}

static FACE_ENGINE: OnceLock<Mutex<EngineState>> = OnceLock::new();

fn engine_lock() -> &'static Mutex<EngineState> {
    FACE_ENGINE.get_or_init(|| {
        Mutex::new(EngineState {
            loaded: None,
            last_used: Instant::now(),
            reaper_running: false,
        })
    })
}

fn ensure_idle_reaper(state: &mut EngineState) {
    if state.reaper_running || state.loaded.is_none() {
        return;
    }
    state.reaper_running = true;
    let spawn = std::thread::Builder::new()
        .name("pinclip-face-idle".to_string())
        .spawn(|| loop {
            let sleep_dur = {
                let Ok(mut guard) = engine_lock().lock() else {
                    return;
                };
                if guard.loaded.is_none() {
                    guard.reaper_running = false;
                    return;
                }
                let elapsed = guard.last_used.elapsed();
                let ttl = Duration::from_secs(IDLE_UNLOAD_SECS);
                if elapsed >= ttl {
                    let dropped = guard.loaded.take();
                    guard.reaper_running = false;
                    drop(guard);
                    drop(dropped);
                    ort_runtime::reclaim_os_memory();
                    return;
                }
                (ttl - elapsed).min(Duration::from_secs(15))
            };
            std::thread::sleep(sleep_dur);
        });
    if spawn.is_err() {
        state.reaper_running = false;
    }
}

/// Drops the cached YuNet ONNX session immediately (used on pack install/remove and idle expiry).
pub fn unload_engine() {
    let dropped = engine_lock().lock().ok().and_then(|mut guard| guard.loaded.take());
    if dropped.is_some() {
        drop(dropped);
        ort_runtime::reclaim_os_memory();
    }
}

fn load_engine(pack: &ResolvedPack, data_dir: &Path) -> Result<LoadedFaceDetector, String> {
    let model_path = pack.dir.join(FACE_MODEL_FILE);
    let env = ort_runtime::ensure_environment_for_pack(&pack.dir, data_dir)?;
    let session = ort_runtime::create_low_memory_session(
        env,
        &model_path,
        GraphOptimizationLevel::Level1,
        "YuNet",
    )?;

    let input_name = session
        .inputs()
        .first()
        .map(|i| i.name().to_string())
        .unwrap_or_else(|| "input".to_string());

    Ok(LoadedFaceDetector {
        version: pack.manifest.version.clone(),
        dir: pack.dir.clone(),
        session,
        input_name,
        threshold: privacy_pack::face_threshold(&pack.manifest),
    })
}

#[derive(Debug, Clone, Copy)]
struct FaceProposal {
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
    score: f32,
}

fn prepare_yunet_input(image: PrivacyImage<'_>) -> Option<(Vec<f32>, f32, u32, u32)> {
    let (orig_w, orig_h) = (image.width(), image.height());
    if orig_w < 16 || orig_h < 16 {
        return None;
    }
    let scale = (INPUT_SIZE as f32 / orig_w as f32).min(INPUT_SIZE as f32 / orig_h as f32);
    let rw = ((orig_w as f32 * scale).round() as usize).clamp(1, INPUT_SIZE);
    let rh = ((orig_h as f32 * scale).round() as usize).clamp(1, INPUT_SIZE);

    let src = image.bytes();
    let sw = orig_w as usize;
    let sh = orig_h as usize;
    let plane = INPUT_SIZE * INPUT_SIZE;
    let mut tensor = vec![0.0f32; 3 * plane];

    // OpenCV YuNet expects NCHW BGR float32 in [0, 255] with zero right/bottom padding.
    for y in 0..rh {
        let sy = (y * sh) / rh;
        let src_row = sy * sw * 4;
        let dst_row = y * INPUT_SIZE;
        for x in 0..rw {
            let sx = (x * sw) / rw;
            let si = src_row + sx * 4;
            let di = dst_row + x;
            tensor[di] = f32::from(src[si]);                 // B
            tensor[plane + di] = f32::from(src[si + 1]);     // G
            tensor[2 * plane + di] = f32::from(src[si + 2]); // R
        }
    }

    Some((tensor, scale, orig_w, orig_h))
}

fn decode_yunet_stride(
    cls: &[f32],
    obj: &[f32],
    bbox: &[f32],
    stride: usize,
    threshold: f32,
    out: &mut Vec<FaceProposal>,
) {
    let cols = INPUT_SIZE / stride;
    let rows = INPUT_SIZE / stride;
    let count = cols * rows;
    if cls.len() < count || obj.len() < count || bbox.len() < count * 4 {
        return;
    }
    let s = stride as f32;
    for y in 0..rows {
        for x in 0..cols {
            let idx = y * cols + x;
            let c = cls[idx].clamp(0.0, 1.0);
            let o = obj[idx].clamp(0.0, 1.0);
            let score = (c * o).sqrt();
            if score < threshold {
                continue;
            }
            let b = idx * 4;
            let dx = bbox[b];
            let dy = bbox[b + 1];
            let dw = bbox[b + 2].clamp(-10.0, 10.0);
            let dh = bbox[b + 3].clamp(-10.0, 10.0);

            let cx = (x as f32 + dx) * s;
            let cy = (y as f32 + dy) * s;
            let w = dw.exp() * s;
            let h = dh.exp() * s;
            if w < 6.0 || h < 6.0 {
                continue;
            }
            out.push(FaceProposal {
                x1: cx - w * 0.5,
                y1: cy - h * 0.5,
                x2: cx + w * 0.5,
                y2: cy + h * 0.5,
                score,
            });
        }
    }
}

fn iou(a: &FaceProposal, b: &FaceProposal) -> f32 {
    let ix1 = a.x1.max(b.x1);
    let iy1 = a.y1.max(b.y1);
    let ix2 = a.x2.min(b.x2);
    let iy2 = a.y2.min(b.y2);
    let inter = (ix2 - ix1).max(0.0) * (iy2 - iy1).max(0.0);
    if inter <= 0.0 {
        return 0.0;
    }
    let area_a = (a.x2 - a.x1).max(0.0) * (a.y2 - a.y1).max(0.0);
    let area_b = (b.x2 - b.x1).max(0.0) * (b.y2 - b.y1).max(0.0);
    let denom = area_a + area_b - inter;
    if denom <= 0.0 { 0.0 } else { inter / denom }
}

fn nms_boxes(mut proposals: Vec<FaceProposal>, iou_threshold: f32) -> Vec<FaceProposal> {
    proposals.sort_by(|a, b| b.score.total_cmp(&a.score));
    let mut kept: Vec<FaceProposal> = Vec::new();
    for cand in proposals {
        if kept.iter().all(|k| iou(k, &cand) <= iou_threshold) {
            kept.push(cand);
        }
    }
    kept
}

impl LoadedFaceDetector {
    fn detect(&mut self, image: PrivacyImage<'_>) -> Result<Vec<PrivacyRegion>, String> {
        let Some((input_data, scale, orig_w, orig_h)) = prepare_yunet_input(image) else {
            return Ok(Vec::new());
        };
        let input = Tensor::<f32>::from_array(([1usize, 3, INPUT_SIZE, INPUT_SIZE], input_data))
            .map_err(|e| format!("创建 YuNet 输入张量失败: {e}"))?;
        let outputs = self
            .session
            .run(ort::inputs![self.input_name.as_str() => input])
            .map_err(|e| format!("运行 YuNet 人脸检测失败: {e}"))?;

        let mut proposals = Vec::new();
        for stride in [8usize, 16, 32] {
            let cls_name = format!("cls_{stride}");
            let obj_name = format!("obj_{stride}");
            let bbox_name = format!("bbox_{stride}");
            let (Some(cls_v), Some(obj_v), Some(bbox_v)) = (
                outputs.get(cls_name.as_str()),
                outputs.get(obj_name.as_str()),
                outputs.get(bbox_name.as_str()),
            ) else {
                return Err(format!("Missing YuNet outputs for stride {stride}"));
            };
            let (_, cls) = cls_v.try_extract_tensor::<f32>().map_err(|e| format!("{cls_name}: {e}"))?;
            let (_, obj) = obj_v.try_extract_tensor::<f32>().map_err(|e| format!("{obj_name}: {e}"))?;
            let (_, bbox) = bbox_v.try_extract_tensor::<f32>().map_err(|e| format!("{bbox_name}: {e}"))?;
            let count = (INPUT_SIZE / stride).pow(2);
            if cls.len() != count || obj.len() != count || bbox.len() != count * 4 {
                return Err(format!("Unexpected YuNet output size for stride {stride}"));
            }
            decode_yunet_stride(cls, obj, bbox, stride, self.threshold, &mut proposals);
        }

        let kept = nms_boxes(proposals, NMS_IOU_THRESHOLD);
        let ow = orig_w as f64;
        let oh = orig_h as f64;
        let inv_scale = 1.0 / f64::from(scale);
        let mut regions = Vec::new();

        for face in kept {
            let x1 = f64::from(face.x1) * inv_scale;
            let y1 = f64::from(face.y1) * inv_scale;
            let x2 = f64::from(face.x2) * inv_scale;
            let y2 = f64::from(face.y2) * inv_scale;
            let w = x2 - x1;
            let h = y2 - y1;
            if w <= 0.0 || h <= 0.0 {
                continue;
            }
            // Gently pad around face to cover hair/forehead and chin cleanly.
            let nx = ((x1 - w * 0.14) / ow).clamp(0.0, 1.0);
            let ny = ((y1 - h * 0.22) / oh).clamp(0.0, 1.0);
            let nr = ((x2 + w * 0.14) / ow).clamp(0.0, 1.0);
            let nb = ((y2 + h * 0.14) / oh).clamp(0.0, 1.0);
            let nw = nr - nx;
            let nh = nb - ny;
            if nw >= 0.01 && nh >= 0.01 {
                regions.push(PrivacyRegion {
                    x: nx,
                    y: ny,
                    width: nw,
                    height: nh,
                    kind: PrivacyKind::Avatar,
                });
            }
        }

        Ok(regions)
    }
}

/// Runs YuNet face detection via the isolated `PinClip-PackWorker` child process.
/// Returns `Ok(None)` immediately without spawning a worker when no face pack is installed.
pub(crate) fn detect_faces(
    image: PrivacyImage<'_>,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<Vec<PrivacyRegion>>, String> {
    if privacy_pack::resolve_face_pack(data_dir, bundled_packs_dir).is_none() {
        return Ok(None);
    }
    crate::pack_worker::privacy_face(image, data_dir, bundled_packs_dir)
}

/// In-process YuNet execution invoked inside `PinClip-PackWorker`.
pub(crate) fn detect_faces_inprocess(
    image: PrivacyImage<'_>,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<Vec<PrivacyRegion>>, String> {
    let Some(pack) = privacy_pack::resolve_face_pack(data_dir, bundled_packs_dir) else {
        unload_engine();
        return Ok(None);
    };
    let mut guard = engine_lock().lock().map_err(|_| "YuNet session lock failed")?;
    if guard.loaded.as_ref().is_none_or(|engine| {
        engine.version != pack.manifest.version || engine.dir != pack.dir
    }) {
        guard.loaded = None;
        guard.loaded = Some(crate::privacy_scan::trace_stage("yunet_model_load", || {
            load_engine(&pack, data_dir)
        })?);
    }
    let result = guard.loaded.as_mut().expect("loaded YuNet session").detect(image);
    guard.last_used = Instant::now();
    ensure_idle_reaper(&mut guard);
    drop(guard);
    ort_runtime::reclaim_os_memory();
    result.map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_yunet_stride_and_suppresses_overlaps_with_nms() {
        let stride = 32usize;
        let cols = INPUT_SIZE / stride; // 20
        let count = cols * cols;
        let mut cls = vec![0.0f32; count];
        let mut obj = vec![0.0f32; count];
        let mut bbox = vec![0.0f32; count * 4];

        // Put two overlapping high-confidence proposals at (5, 5) and (5, 6)
        let idx1 = 5 * cols + 5;
        cls[idx1] = 0.90;
        obj[idx1] = 0.95;
        bbox[idx1 * 4] = 0.5;
        bbox[idx1 * 4 + 1] = 0.5;
        bbox[idx1 * 4 + 2] = 2.0_f32.ln(); // w = 2 * 32 = 64
        bbox[idx1 * 4 + 3] = 2.0_f32.ln(); // h = 64

        let idx2 = 5 * cols + 6;
        cls[idx2] = 0.80;
        obj[idx2] = 0.85;
        bbox[idx2 * 4] = -0.3;
        bbox[idx2 * 4 + 1] = 0.5;
        bbox[idx2 * 4 + 2] = 2.0_f32.ln();
        bbox[idx2 * 4 + 3] = 2.0_f32.ln();

        let mut proposals = Vec::new();
        decode_yunet_stride(&cls, &obj, &bbox, stride, 0.72, &mut proposals);
        assert_eq!(proposals.len(), 2);

        let kept = nms_boxes(proposals, NMS_IOU_THRESHOLD);
        assert_eq!(kept.len(), 1);
        assert!((kept[0].x2 - kept[0].x1 - 64.0).abs() < 0.5);
        assert!((kept[0].y2 - kept[0].y1 - 64.0).abs() < 0.5);
    }

    #[test]
    fn yunet_pack_loads_and_runs_inference_cleanly() {
        let Ok(packs_root) = std::env::var("PINCLIP_PRIVACY_TEST_PACKS_DIR") else {
            return;
        };
        let pixels = vec![230; 320 * 240 * 4];
        let image = PrivacyImage::from_bgra(&pixels, 320, 240).unwrap();
        let temp_data = std::env::temp_dir().join("pinclip_yunet_test_data");
        let pack = privacy_pack::resolve_face_pack(&temp_data, Some(Path::new(&packs_root)))
            .expect("resolve a privacy pack with YuNet");
        let t = Instant::now();
        let mut detector = load_engine(&pack, &temp_data).expect("load YuNet session");
        let regions = detector.detect(image).expect("run cold YuNet inference");
        println!("yunet cold load + inference: {}ms (faces={})", t.elapsed().as_millis(), regions.len());
        let t2 = Instant::now();
        let regions2 = detector.detect(image).expect("run warm YuNet inference");
        println!("yunet warm inference: {}ms (faces={})", t2.elapsed().as_millis(), regions2.len());
        assert!(regions.is_empty());
        assert!(regions2.is_empty());
    }
}
