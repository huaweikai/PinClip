use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

#[cfg(target_os = "windows")]
use sha2::{Digest, Sha256};

use ort::environment::Environment;
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;
use serde::Deserialize;
use tokenizers::{Encoding, Tokenizer};

use crate::packs::ResolvedPack;
use crate::privacy::{region_for_bytes, PrivacyKind, PrivacyRegion};
use crate::privacy_pack::{self, LABELS_FILE, MODEL_FILE, TOKENIZER_FILE};
use crate::translate::ocr::OcrBlock;

const MAX_SEQ_LEN: usize = 512;
const CHUNK_CHARS: usize = 280;
const CHUNK_OVERLAP: usize = 40;
const IDLE_UNLOAD_SECS: u64 = 90;

struct LoadedNer {
    version: String,
    dir: PathBuf,
    tokenizer: Tokenizer,
    session: Session,
    id2label: Vec<String>,
    threshold: f32,
}

struct EngineState {
    loaded: Option<LoadedNer>,
    last_used: Instant,
    reaper_running: bool,
}

#[derive(Deserialize)]
struct LabelsFile {
    id2label: HashMap<String, String>,
}

static ORT_ENV: OnceLock<Environment> = OnceLock::new();
static NER_ENGINE: OnceLock<Mutex<EngineState>> = OnceLock::new();

fn engine_lock() -> &'static Mutex<EngineState> {
    NER_ENGINE.get_or_init(|| {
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
        .name("pinclip-ner-idle".to_string())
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
                    guard.loaded = None;
                    guard.reaper_running = false;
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

fn ensure_environment(lib_path: &Path) -> Result<&'static Environment, String> {
    if let Some(env) = ORT_ENV.get() {
        return Ok(env);
    }
    if !lib_path.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", lib_path.display()));
    }
    let builder =
        ort::init_from(lib_path).map_err(|e| format!("加载 ONNX Runtime 运行库失败: {e}"))?;
    let env = builder
        .with_name("pinclip")
        .with_telemetry(false)
        .build()
        .map_err(|e| format!("初始化 ONNX Runtime 环境失败: {e}"))?;
    let _ = ORT_ENV.set(env);
    ORT_ENV
        .get()
        .ok_or_else(|| "初始化 ONNX Runtime 环境失败".to_string())
}

#[cfg(target_os = "windows")]
fn runtime_library_for_pack(pack: &ResolvedPack, data_dir: &Path) -> Result<PathBuf, String> {
    let source = privacy_pack::runtime_library_path(&pack.dir);
    if !source.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", source.display()));
    }
    // Windows locks mapped DLL files, so load from a content-addressed copy under the
    // data directory instead of the pack dir; this keeps user packs removable and replaceable.
    let bytes = std::fs::read(&source)
        .map_err(|e| format!("读取 ONNX Runtime 运行库失败: {e}"))?;
    let digest = Sha256::digest(&bytes);
    let hash = digest
        .iter()
        .take(8)
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let runtime_dir = data_dir.join("packs").join("runtime");
    std::fs::create_dir_all(&runtime_dir)
        .map_err(|e| format!("创建运行库缓存目录失败: {e}"))?;
    let target = runtime_dir.join(format!("onnxruntime-{hash}.dll"));
    if !target.is_file() {
        let tmp = runtime_dir.join(format!(".onnxruntime-{hash}.{}.tmp", std::process::id()));
        std::fs::write(&tmp, &bytes).map_err(|e| format!("写入运行库缓存失败: {e}"))?;
        if let Err(err) = std::fs::rename(&tmp, &target) {
            let _ = std::fs::remove_file(&tmp);
            if !target.is_file() {
                return Err(format!("安装运行库缓存失败: {err}"));
            }
        }
    }
    // Best-effort cleanup of superseded runtimes; locked ones are skipped until next launch.
    if let Ok(entries) = std::fs::read_dir(&runtime_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path == target {
                continue;
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with("onnxruntime-") && name.ends_with(".dll") {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
    Ok(target)
}

#[cfg(not(target_os = "windows"))]
fn runtime_library_for_pack(pack: &ResolvedPack, _data_dir: &Path) -> Result<PathBuf, String> {
    let source = privacy_pack::runtime_library_path(&pack.dir);
    if !source.is_file() {
        return Err(format!("缺少 ONNX Runtime 运行库: {}", source.display()));
    }
    Ok(source)
}

fn load_engine(pack: &ResolvedPack, data_dir: &Path) -> Result<LoadedNer, String> {
    let lib_path = runtime_library_for_pack(pack, data_dir)?;
    let env = ensure_environment(&lib_path)?;

    let tokenizer_path = pack.dir.join(TOKENIZER_FILE);
    let tokenizer =
        Tokenizer::from_file(&tokenizer_path).map_err(|e| format!("加载分词器失败: {e}"))?;

    let labels_bytes = std::fs::read(pack.dir.join(LABELS_FILE))
        .map_err(|e| format!("读取标签映射失败: {e}"))?;
    let labels: LabelsFile =
        serde_json::from_slice(&labels_bytes).map_err(|e| format!("解析标签映射失败: {e}"))?;
    let max_id = labels
        .id2label
        .keys()
        .filter_map(|k| k.parse::<usize>().ok())
        .max()
        .unwrap_or(0);
    if labels.id2label.is_empty() {
        return Err("标签映射为空".to_string());
    }
    let mut id2label = vec!["O".to_string(); max_id + 1];
    for (key, value) in &labels.id2label {
        if let Ok(index) = key.parse::<usize>() {
            if index < id2label.len() {
                id2label[index] = value.clone();
            }
        }
    }

    let threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(2)
        .clamp(1, 4);
    let model_path = pack.dir.join(MODEL_FILE);
    if !model_path.is_file() {
        return Err(format!("缺少模型文件: {}", model_path.display()));
    }
    let session = Session::builder(env)
        .map_err(|e| format!("创建 ONNX Session 失败: {e}"))?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(|e| format!("设置 ONNX 优化级别失败: {e}"))?
        .with_intra_threads(threads)
        .map_err(|e| format!("设置 ONNX 线程数失败: {e}"))?
        .with_inter_threads(1)
        .map_err(|e| format!("设置 ONNX 线程数失败: {e}"))?
        .commit_from_file(&model_path)
        .map_err(|e| format!("加载 AstrLink 模型失败: {e}"))?;

    Ok(LoadedNer {
        version: pack.manifest.version.clone(),
        dir: pack.dir.clone(),
        tokenizer,
        session,
        id2label,
        threshold: privacy_pack::threshold(&pack.manifest),
    })
}

struct ActiveSpan {
    kind: PrivacyKind,
    start: usize,
    end: usize,
    score_sum: f32,
    token_count: usize,
}

fn close_current(cur: &mut Option<ActiveSpan>, out: &mut Vec<(PrivacyKind, usize, usize, f32)>) {
    if let Some(span) = cur.take() {
        let mean = if span.token_count > 0 {
            span.score_sum / span.token_count as f32
        } else {
            0.0
        };
        out.push((span.kind, span.start, span.end, mean));
    }
}

fn decode_bio(
    logits: &[f32],
    token_count: usize,
    offsets: &[(usize, usize)],
    id2label: &[String],
    threshold: f32,
) -> Vec<(PrivacyKind, usize, usize, f32)> {
    let classes = id2label.len();
    if classes == 0 || offsets.len() < token_count || logits.len() < token_count * classes {
        return Vec::new();
    }
    let mut out: Vec<(PrivacyKind, usize, usize, f32)> = Vec::new();
    let mut cur: Option<ActiveSpan> = None;

    for (i, &(start, end)) in offsets.iter().take(token_count).enumerate() {
        if start == end {
            close_current(&mut cur, &mut out);
            continue;
        }
        let row = &logits[i * classes..(i + 1) * classes];
        let mut best_idx = 0usize;
        let mut best_logit = f32::NEG_INFINITY;
        for (idx, &v) in row.iter().enumerate() {
            if v > best_logit {
                best_logit = v;
                best_idx = idx;
            }
        }
        let sum_exp: f32 = row.iter().map(|v| (v - best_logit).exp()).sum();
        let prob = if sum_exp > 0.0 { 1.0 / sum_exp } else { 0.0 };

        let label = id2label.get(best_idx).map(String::as_str).unwrap_or("O");
        let (tag, kind) = match label.split_once('-') {
            Some((tag, kind)) => (tag, Some(kind)),
            None => (label, None),
        };
        let mapped = match (tag, kind) {
            ("B", Some("private_person")) | ("I", Some("private_person")) => {
                Some((tag == "B", PrivacyKind::Person))
            }
            ("B", Some("private_address")) | ("I", Some("private_address")) => {
                Some((tag == "B", PrivacyKind::Address))
            }
            ("B", Some("common_secret")) | ("I", Some("common_secret")) => {
                Some((tag == "B", PrivacyKind::Secret))
            }
            _ => None,
        };

        let Some((is_begin, target_kind)) = mapped else {
            close_current(&mut cur, &mut out);
            continue;
        };

        let should_start = is_begin || cur.as_ref().map(|s| s.kind != target_kind).unwrap_or(true);
        if should_start {
            close_current(&mut cur, &mut out);
            cur = Some(ActiveSpan {
                kind: target_kind,
                start,
                end,
                score_sum: prob,
                token_count: 1,
            });
        } else if let Some(span) = cur.as_mut() {
            span.end = span.end.max(end);
            span.score_sum += prob;
            span.token_count += 1;
        }
    }
    close_current(&mut cur, &mut out);
    out.into_iter()
        .filter(|(_, s, e, score)| e > s && *score >= threshold)
        .collect()
}

fn chunk_ranges_with_overlap(text: &str, chunk_chars: usize, overlap_chars: usize) -> Vec<(usize, usize)> {
    if text.is_empty() {
        return Vec::new();
    }
    let char_starts: Vec<usize> = text.char_indices().map(|(i, _)| i).collect();
    let total_chars = char_starts.len();
    if total_chars <= chunk_chars {
        return vec![(0, text.len())];
    }
    let step = chunk_chars.saturating_sub(overlap_chars).max(1);
    let mut ranges = Vec::new();
    let mut idx = 0usize;
    while idx < total_chars {
        let start_byte = char_starts[idx];
        let end_idx = (idx + chunk_chars).min(total_chars);
        let end_byte = if end_idx < total_chars {
            char_starts[end_idx]
        } else {
            text.len()
        };
        ranges.push((start_byte, end_byte));
        if end_idx >= total_chars {
            break;
        }
        idx += step;
    }
    ranges
}

impl LoadedNer {
    fn run_encoding(
        &mut self,
        encoding: &Encoding,
        base_offset: usize,
        block: &OcrBlock,
        out: &mut Vec<PrivacyRegion>,
    ) -> Result<(), String> {
        let ids: Vec<i64> = encoding.get_ids().iter().map(|&v| i64::from(v)).collect();
        let len = ids.len();
        if len == 0 || len > MAX_SEQ_LEN {
            return Err(format!("输入长度超出模型限制（{len} tokens）"));
        }
        let input_ids = Tensor::<i64>::from_array(([1usize, len], ids))
            .map_err(|e| format!("创建输入张量失败: {e}"))?;
        let attention_mask = Tensor::<i64>::from_array(([1usize, len], vec![1i64; len]))
            .map_err(|e| format!("创建输入张量失败: {e}"))?;
        let token_type_ids = Tensor::<i64>::from_array(([1usize, len], vec![0i64; len]))
            .map_err(|e| format!("创建输入张量失败: {e}"))?;
        let mut outputs = self
            .session
            .run(ort::inputs![
                "input_ids" => input_ids,
                "attention_mask" => attention_mask,
                "token_type_ids" => token_type_ids
            ])
            .map_err(|e| format!("运行 AstrLink 模型失败: {e}"))?;
        let logits_value = outputs
            .remove("logits")
            .ok_or_else(|| "模型没有输出 logits".to_string())?;
        let (_shape, data) = logits_value
            .try_extract_tensor::<f32>()
            .map_err(|e| format!("读取模型输出失败: {e}"))?;

        let offsets = encoding.get_offsets();
        let spans = decode_bio(data, len, offsets, &self.id2label, self.threshold);
        for (kind, start, end, _score) in spans {
            let abs_start = base_offset + start;
            let abs_end = base_offset + end;
            if abs_end > block.text.len() || abs_start >= abs_end {
                continue;
            }
            out.push(region_for_bytes(block, &block.text, abs_start, abs_end, kind));
        }
        Ok(())
    }

    fn run_chunk_safe(
        &mut self,
        chunk: &str,
        base_offset: usize,
        block: &OcrBlock,
        out: &mut Vec<PrivacyRegion>,
        depth: u8,
    ) {
        if chunk.trim().is_empty() {
            return;
        }
        let encoding = match self.tokenizer.encode(chunk, true) {
            Ok(enc) => enc,
            Err(err) => {
                eprintln!("[privacy-ner] 分词失败: {err}");
                return;
            }
        };
        if encoding.get_ids().len() <= MAX_SEQ_LEN {
            if let Err(err) = self.run_encoding(&encoding, base_offset, block, out) {
                eprintln!("[privacy-ner] {err}");
            }
            return;
        }
        // Bisect dense subword chunks that still exceed MAX_SEQ_LEN so no window is dropped.
        let char_count = chunk.chars().count();
        if depth >= 4 || char_count < 8 {
            return;
        }
        let mid_idx = char_count / 2;
        if let Some((mid_byte, _)) = chunk.char_indices().nth(mid_idx) {
            self.run_chunk_safe(&chunk[..mid_byte], base_offset, block, out, depth + 1);
            self.run_chunk_safe(
                &chunk[mid_byte..],
                base_offset + mid_byte,
                block,
                out,
                depth + 1,
            );
        }
    }

    fn detect_block(&mut self, block: &OcrBlock, out: &mut Vec<PrivacyRegion>) {
        if block.text.trim().is_empty() {
            return;
        }
        // Short OCR lines (the common case) tokenize once and go through a single forward pass.
        if let Ok(encoding) = self.tokenizer.encode(block.text.as_str(), true) {
            if encoding.get_ids().len() <= MAX_SEQ_LEN {
                if let Err(err) = self.run_encoding(&encoding, 0, block, out) {
                    eprintln!("[privacy-ner] {err}");
                }
                return;
            }
        }
        for (start, end) in chunk_ranges_with_overlap(&block.text, CHUNK_CHARS, CHUNK_OVERLAP) {
            let chunk = &block.text[start..end];
            self.run_chunk_safe(chunk, start, block, out, 0);
        }
    }
}

/// Drops the cached NER session immediately (used on pack install/remove and idle expiry).
pub fn unload_engine() {
    if let Ok(mut guard) = engine_lock().lock() {
        guard.loaded = None;
    }
}

/// Runs the optional AstrLink NER pack over OCR blocks; returns an empty list when the pack is missing or broken.
pub fn detect_regions(
    blocks: &[OcrBlock],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Vec<PrivacyRegion> {
    let Some(pack) = privacy_pack::resolve_pack(data_dir, bundled_packs_dir) else {
        unload_engine();
        return Vec::new();
    };
    let Ok(mut guard) = engine_lock().lock() else {
        return Vec::new();
    };
    let needs_reload = match guard.loaded.as_ref() {
        Some(engine) => engine.version != pack.manifest.version || engine.dir != pack.dir,
        None => true,
    };
    if needs_reload {
        guard.loaded = None;
        match load_engine(&pack, data_dir) {
            Ok(engine) => guard.loaded = Some(engine),
            Err(err) => {
                eprintln!("[privacy-ner] {err}");
                return Vec::new();
            }
        }
    }
    let mut regions = Vec::new();
    if let Some(engine) = guard.loaded.as_mut() {
        for block in blocks {
            engine.detect_block(block, &mut regions);
        }
    }
    guard.last_used = Instant::now();
    ensure_idle_reaper(&mut guard);
    regions
}

#[cfg(test)]
mod tests {
    use super::*;

    fn label_index(id2label: &[String], label: &str) -> usize {
        id2label.iter().position(|l| l == label).unwrap_or(0)
    }

    #[test]
    fn bio_decode_keeps_only_supported_entities_and_uses_mean_confidence() {
        let id2label = vec![
            "O".to_string(),
            "B-private_person".to_string(),
            "I-private_person".to_string(),
            "B-phone".to_string(),
            "B-common_secret".to_string(),
        ];
        let mut logits = vec![-5.0f32; 5 * 5];
        // token 0: B-private_person (high), token 1: I-private_person (slightly softer ~0.73),
        // mean > 0.85 should keep the span; token 2: B-phone (ignored), token 3: O, token 4: B-common_secret
        let picks = [
            (label_index(&id2label, "B-private_person"), 5.0f32),
            (label_index(&id2label, "I-private_person"), -2.6f32),
            (label_index(&id2label, "B-phone"), 5.0f32),
            (0usize, 5.0f32),
            (label_index(&id2label, "B-common_secret"), 5.0f32),
        ];
        for (i, (pick, val)) in picks.iter().enumerate() {
            logits[i * 5 + *pick] = *val;
        }
        let offsets = [(1, 2), (2, 3), (4, 9), (9, 10), (10, 14)];
        let spans = decode_bio(&logits, 5, &offsets, &id2label, 0.8);
        assert_eq!(spans.len(), 2);
        assert_eq!(spans[0].0, PrivacyKind::Person);
        assert_eq!((spans[0].1, spans[0].2), (1, 3));
        assert_eq!(spans[1].0, PrivacyKind::Secret);
        assert_eq!((spans[1].1, spans[1].2), (10, 14));
    }

    #[test]
    fn chunk_ranges_overlap_covers_entire_utf8_text() {
        let text = "北京市海淀区中关村大街27号".repeat(30);
        let ranges = chunk_ranges_with_overlap(&text, 100, 20);
        assert!(ranges.len() >= 4);
        assert_eq!(ranges.first().unwrap().0, 0);
        assert_eq!(ranges.last().unwrap().1, text.len());
        for pair in ranges.windows(2) {
            assert!(pair[1].0 < pair[0].1, "adjacent chunks must overlap");
        }
    }

    #[test]
    fn ner_pack_detects_person_address_and_secret() {
        let Ok(packs_root) = std::env::var("PINCLIP_PRIVACY_TEST_PACKS_DIR") else {
            return;
        };
        let block = |text: &str| OcrBlock {
            text: text.to_string(),
            x: 0.05,
            y: 0.10,
            width: 0.90,
            height: 0.05,
            bg_color: "transparent".to_string(),
            text_color: "transparent".to_string(),
        };
        let blocks = vec![
            block("请联系张伟，电话 13812345678，收货地址：北京市海淀区中关村大街 27 号。"),
            block("服务器配置：api_key = \"q7Vt2LmX9pRk4sWz8bNc3yHd6fJg1aE5\""),
        ];
        let temp_data = std::env::temp_dir().join("pinclip_ner_test_data");
        let regions = detect_regions(&blocks, &temp_data, Some(Path::new(&packs_root)));
        for r in &regions {
            println!("region {:?} x={:.3} y={:.3} w={:.3} h={:.3}", r.kind, r.x, r.y, r.width, r.height);
        }
        assert!(regions.iter().any(|r| r.kind == PrivacyKind::Person), "person missing");
        assert!(regions.iter().any(|r| r.kind == PrivacyKind::Address), "address missing");
        assert!(regions.iter().any(|r| r.kind == PrivacyKind::Secret), "secret missing");
    }
}
