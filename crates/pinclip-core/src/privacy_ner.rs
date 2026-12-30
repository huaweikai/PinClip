use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::Tensor;
use serde::{Deserialize, Serialize};
use tokenizers::{Encoding, Tokenizer};

use crate::ort_runtime;
use crate::packs::ResolvedPack;
use crate::privacy::PrivacyKind;
use crate::privacy_pack::{self, LABELS_FILE, MODEL_FILE, TOKENIZER_FILE};
use crate::translate::ocr::OcrBlock;

const MAX_SEQ_LEN: usize = 512;
const CHUNK_CHARS: usize = 280;
const CHUNK_OVERLAP: usize = 40;
const IDLE_UNLOAD_SECS: u64 = 60;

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

fn load_engine(pack: &ResolvedPack, data_dir: &Path) -> Result<LoadedNer, String> {
    let env = ort_runtime::ensure_environment_for_pack(&pack.dir, data_dir)?;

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

    let model_path = pack.dir.join(MODEL_FILE);
    let session = ort_runtime::create_low_memory_session(
        env,
        &model_path,
        GraphOptimizationLevel::Level1,
        "AstrLink",
    )?;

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

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct NerMatch {
    pub block_idx: usize,
    pub start: usize,
    pub end: usize,
    pub kind: PrivacyKind,
}

struct PackedLine {
    block_idx: usize,
    chunk_start: usize,
    chunk_end: usize,
}

fn map_packed_spans_to_blocks(
    spans: &[(PrivacyKind, usize, usize, f32)],
    lines: &[PackedLine],
    blocks: &[OcrBlock],
    out: &mut Vec<NerMatch>,
) {
    for &(kind, span_start, span_end, _score) in spans {
        for line in lines {
            if span_end <= line.chunk_start || span_start >= line.chunk_end {
                continue;
            }
            let block = &blocks[line.block_idx];
            let local_start = span_start.saturating_sub(line.chunk_start);
            let local_end = (span_end.min(line.chunk_end)).saturating_sub(line.chunk_start);
            if local_start >= local_end || local_end > block.text.len() {
                continue;
            }
            let Some(slice) = block.text.get(local_start..local_end) else {
                continue;
            };
            let trimmed = slice.trim();
            if trimmed.is_empty() {
                continue;
            }
            let trim_lead = slice.len() - slice.trim_start().len();
            let adj_start = local_start + trim_lead;
            let adj_end = adj_start + trimmed.len();
            if adj_start < adj_end && adj_end <= block.text.len() {
                out.push(NerMatch {
                    block_idx: line.block_idx,
                    start: adj_start,
                    end: adj_end,
                    kind,
                });
            }
        }
    }
}

impl LoadedNer {
    fn infer_encoding(&mut self, encoding: &Encoding) -> Result<Vec<(PrivacyKind, usize, usize, f32)>, String> {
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
        Ok(decode_bio(data, len, offsets, &self.id2label, self.threshold))
    }

    fn run_encoding(
        &mut self,
        encoding: &Encoding,
        base_offset: usize,
        block_idx: usize,
        block: &OcrBlock,
        out: &mut Vec<NerMatch>,
    ) -> Result<(), String> {
        for (kind, start, end, _) in self.infer_encoding(encoding)? {
            let abs_start = base_offset + start;
            let abs_end = base_offset + end;
            if abs_start >= abs_end || block.text.get(abs_start..abs_end).is_none() {
                continue;
            }
            out.push(NerMatch {
                block_idx,
                start: abs_start,
                end: abs_end,
                kind,
            });
        }
        Ok(())
    }

    fn run_chunk_safe(
        &mut self,
        chunk: &str,
        base_offset: usize,
        block_idx: usize,
        block: &OcrBlock,
        out: &mut Vec<NerMatch>,
        depth: u8,
    ) -> Result<(), String> {
        if chunk.trim().is_empty() {
            return Ok(());
        }
        let encoding = self
            .tokenizer
            .encode(chunk, true)
            .map_err(|e| format!("分词失败: {e}"))?;
        if encoding.get_ids().len() <= MAX_SEQ_LEN {
            return self.run_encoding(&encoding, base_offset, block_idx, block, out);
        }
        // Bisect dense subword chunks that still exceed MAX_SEQ_LEN.
        let char_count = chunk.chars().count();
        if depth >= 4 || char_count < 8 {
            return Err("NER chunk exceeds model input length".into());
        }
        let (mid_byte, _) = chunk
            .char_indices()
            .nth(char_count / 2)
            .ok_or_else(|| "Cannot split NER input".to_string())?;
        self.run_chunk_safe(
            &chunk[..mid_byte],
            base_offset,
            block_idx,
            block,
            out,
            depth + 1,
        )?;
        self.run_chunk_safe(
            &chunk[mid_byte..],
            base_offset + mid_byte,
            block_idx,
            block,
            out,
            depth + 1,
        )
    }

    fn detect_block(
        &mut self,
        block_idx: usize,
        block: &OcrBlock,
        out: &mut Vec<NerMatch>,
    ) -> Result<(), String> {
        if block.text.trim().is_empty() {
            return Ok(());
        }
        if let Ok(encoding) = self.tokenizer.encode(block.text.as_str(), true) {
            if encoding.get_ids().len() <= MAX_SEQ_LEN {
                return self.run_encoding(&encoding, 0, block_idx, block, out);
            }
        }
        for (start, end) in chunk_ranges_with_overlap(&block.text, CHUNK_CHARS, CHUNK_OVERLAP) {
            self.run_chunk_safe(&block.text[start..end], start, block_idx, block, out, 0)?;
        }
        Ok(())
    }

    /// Packs short OCR lines together to reduce per-line inference and preserve context.
    fn detect_blocks_packed(&mut self, blocks: &[OcrBlock], out: &mut Vec<NerMatch>) -> Result<(), String> {
        let mut buf = String::new();
        let mut buf_chars = 0usize;
        let mut lines: Vec<PackedLine> = Vec::new();

        let flush = |engine: &mut LoadedNer,
                     buf: &mut String,
                     buf_chars: &mut usize,
                     lines: &mut Vec<PackedLine>,
                     out: &mut Vec<NerMatch>| -> Result<(), String> {
            if lines.is_empty() {
                return Ok(());
            }
            let encoding = engine.tokenizer.encode(buf.as_str(), true).map_err(|e| format!("分词失败: {e}"))?;
            if encoding.get_ids().len() <= MAX_SEQ_LEN {
                let spans = engine.infer_encoding(&encoding)?;
                map_packed_spans_to_blocks(&spans, lines, blocks, out);
            } else {
                for line in lines.iter() {
                    engine.detect_block(line.block_idx, &blocks[line.block_idx], out)?;
                }
            }
            buf.clear();
            *buf_chars = 0;
            lines.clear();
            Ok(())
        };

        for (idx, block) in blocks.iter().enumerate() {
            if block.text.trim().is_empty() {
                continue;
            }
            let chars = block.text.chars().count();
            if chars > CHUNK_CHARS {
                flush(self, &mut buf, &mut buf_chars, &mut lines, out)?;
                self.detect_block(idx, block, out)?;
                continue;
            }
            let sep_chars = usize::from(!buf.is_empty());
            if !lines.is_empty() && buf_chars + sep_chars + chars > CHUNK_CHARS {
                flush(self, &mut buf, &mut buf_chars, &mut lines, out)?;
            }
            if !buf.is_empty() {
                buf.push('\n');
                buf_chars += 1;
            }
            let start = buf.len();
            buf.push_str(&block.text);
            let end = buf.len();
            buf_chars += chars;
            lines.push(PackedLine {
                block_idx: idx,
                chunk_start: start,
                chunk_end: end,
            });
        }
        flush(self, &mut buf, &mut buf_chars, &mut lines, out)
    }
}

/// Drops the cached NER session immediately (used on pack install/remove and idle expiry).
pub fn unload_engine() {
    let dropped = engine_lock().lock().ok().and_then(|mut guard| guard.loaded.take());
    if dropped.is_some() {
        drop(dropped);
        ort_runtime::reclaim_os_memory();
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct NerDetections {
    pub matches: Vec<NerMatch>,
    pub failed: bool,
}

/// Runs NER detection via the isolated `PinClip-PackWorker` child process.
/// Returns `Ok(None)` immediately without spawning a worker when no NER pack is installed.
pub(crate) fn detect_entities(
    blocks: &[OcrBlock],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<NerDetections>, String> {
    if privacy_pack::resolve_pack(data_dir, bundled_packs_dir).is_none() {
        return Ok(None);
    }
    crate::pack_worker::privacy_ner(blocks, data_dir, bundled_packs_dir)
}

/// In-process NER execution invoked inside `PinClip-PackWorker`.
pub(crate) fn detect_entities_inprocess(
    blocks: &[OcrBlock],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<NerDetections>, String> {
    let Some(pack) = privacy_pack::resolve_pack(data_dir, bundled_packs_dir) else {
        unload_engine();
        return Ok(None);
    };
    let mut guard = engine_lock()
        .lock()
        .map_err(|_| "NER session lock failed")?;
    if guard
        .loaded
        .as_ref()
        .is_none_or(|engine| engine.version != pack.manifest.version || engine.dir != pack.dir)
    {
        guard.loaded = None;
        guard.loaded = Some(crate::privacy_scan::trace_stage("ner_model_load", || {
            load_engine(&pack, data_dir)
        })?);
    }
    let mut matches = Vec::new();
    let result = guard
        .loaded
        .as_mut()
        .expect("loaded NER session")
        .detect_blocks_packed(blocks, &mut matches);
    guard.last_used = Instant::now();
    ensure_idle_reaper(&mut guard);
    drop(guard);
    ort_runtime::reclaim_os_memory();
    let failed = if let Err(err) = result {
        eprintln!("[privacy-ner] {err}");
        true
    } else {
        false
    };
    Ok(Some(NerDetections { matches, failed }))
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
    fn packed_span_mapping_routes_offsets_back_to_exact_blocks() {
        let blocks = vec![
            OcrBlock {
                text: "联系人：张伟".to_string(),
                x: 0.1,
                y: 0.1,
                width: 0.4,
                height: 0.05,
                bg_color: "transparent".to_string(),
                text_color: "transparent".to_string(),
                spans: Vec::new(),
            },
            OcrBlock {
                text: "地址：北京市海淀区".to_string(),
                x: 0.1,
                y: 0.2,
                width: 0.5,
                height: 0.05,
                bg_color: "transparent".to_string(),
                text_color: "transparent".to_string(),
                spans: Vec::new(),
            },
        ];
        let joined = format!("{}\n{}", blocks[0].text, blocks[1].text);
        let lines = vec![
            PackedLine {
                block_idx: 0,
                chunk_start: 0,
                chunk_end: blocks[0].text.len(),
            },
            PackedLine {
                block_idx: 1,
                chunk_start: blocks[0].text.len() + 1,
                chunk_end: joined.len(),
            },
        ];
        let p_start = joined.find("张伟").unwrap();
        let a_start = joined.find("北京市海淀区").unwrap();
        let spans = vec![
            (PrivacyKind::Person, p_start, p_start + "张伟".len(), 0.95),
            (PrivacyKind::Address, a_start, a_start + "北京市海淀区".len(), 0.92),
        ];
        let mut out = Vec::new();
        map_packed_spans_to_blocks(&spans, &lines, &blocks, &mut out);
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].kind, PrivacyKind::Person);
        assert_eq!(out[0].block_idx, 0);
        assert_eq!(&blocks[0].text[out[0].start..out[0].end], "张伟");
        assert_eq!(out[1].kind, PrivacyKind::Address);
        assert_eq!(out[1].block_idx, 1);
        assert_eq!(&blocks[1].text[out[1].start..out[1].end], "北京市海淀区");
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
            spans: Vec::new(),
        };
        let blocks = vec![
            block("请联系张伟，电话 13812345678，收货地址：北京市海淀区中关村大街 27 号。"),
            block("服务器配置：api_key = \"q7Vt2LmX9pRk4sWz8bNc3yHd6fJg1aE5\""),
        ];
        let temp_data = std::env::temp_dir().join("pinclip_ner_test_data");
        let detections = detect_entities(&blocks, &temp_data, Some(Path::new(&packs_root)))
            .expect("run NER inference")
            .expect("resolve NER pack");
        assert!(!detections.failed);
        let matches = detections.matches;
        assert!(matches.iter().any(|r| r.kind == PrivacyKind::Person), "person missing");
        assert!(matches.iter().any(|r| r.kind == PrivacyKind::Address), "address missing");
        assert!(matches.iter().any(|r| r.kind == PrivacyKind::Secret), "secret missing");
    }
}
