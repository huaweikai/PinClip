use std::path::Path;
#[cfg(debug_assertions)]
use std::time::Instant;

use image::RgbaImage;
use serde::Serialize;

use crate::privacy::{
    collect_rule_regions, mention_ranges, merge_overlapping_regions, region_for_bytes,
    PrivacyDetectOptions, PrivacyKind, PrivacyRegion,
};
use crate::privacy_avatar::{self, VisualChatDetections};
use crate::privacy_ner::{self, NerMatch};
use crate::translate::ocr::{recognize_privacy_image, OcrBlock};

pub(crate) fn trace_stage<T>(stage: &str, run: impl FnOnce() -> T) -> T {
    #[cfg(debug_assertions)]
    let start = Instant::now();
    let result = run();
    #[cfg(debug_assertions)]
    eprintln!(
        "[privacy-stage] {stage}_ms={:.2}",
        start.elapsed().as_secs_f64() * 1000.0
    );
    #[cfg(not(debug_assertions))]
    let _ = stage;
    result
}

/// Borrowed, top-down, tightly packed 32-bit BGRA. The fourth byte is ignored.
#[derive(Clone, Copy)]
pub struct PrivacyImage<'a> {
    bytes: &'a [u8],
    width: u32,
    height: u32,
}

impl<'a> PrivacyImage<'a> {
    pub fn byte_len(width: u32, height: u32) -> Result<usize, String> {
        let pixels = u64::from(width) * u64::from(height);
        if pixels == 0 || pixels > 64 * 1024 * 1024 {
            return Err("Invalid privacy scan image size".into());
        }
        Ok(pixels as usize * 4)
    }

    pub fn from_bgra(bytes: &'a [u8], width: u32, height: u32) -> Result<Self, String> {
        let len = Self::byte_len(width, height)?;
        let bytes = bytes.get(..len).ok_or("Incomplete privacy scan image")?;
        Ok(Self {
            bytes,
            width,
            height,
        })
    }

    pub(crate) fn bytes(self) -> &'a [u8] {
        self.bytes
    }

    pub(crate) fn width(self) -> u32 {
        self.width
    }

    pub(crate) fn height(self) -> u32 {
        self.height
    }

    pub(crate) fn to_rgba(self) -> RgbaImage {
        let mut rgba = self.bytes.to_vec();
        for pixel in rgba.as_chunks_mut::<4>().0 {
            pixel.swap(0, 2);
            pixel[3] = 255;
        }
        RgbaImage::from_raw(self.width, self.height, rgba).expect("validated BGRA dimensions")
    }

    #[cfg(target_os = "windows")]
    pub(crate) fn resize_bgra(self, width: u32, height: u32) -> Vec<u8> {
        let source_width = self.width as usize;
        let source_height = self.height as usize;
        let width = width as usize;
        let height = height as usize;
        let mut pixels = Vec::with_capacity(width * height * 4);
        for y in 0..height {
            let row = (y * source_height / height) * source_width * 4;
            for x in 0..width {
                let offset = row + (x * source_width / width) * 4;
                pixels.extend_from_slice(&self.bytes[offset..offset + 4]);
            }
        }
        pixels
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum DetectorStatus {
    #[default]
    Skipped,
    Completed,
    Unavailable,
    Failed,
}

#[derive(Default, Serialize)]
pub struct PrivacyScanResult {
    pub needs_pixels: bool,
    pub regions: Vec<PrivacyRegion>,
    pub ocr: DetectorStatus,
    pub ner: DetectorStatus,
    pub chat: DetectorStatus,
    pub faces: DetectorStatus,
}

#[derive(Default)]
struct DetectorResult {
    regions: Vec<PrivacyRegion>,
    status: DetectorStatus,
}

#[derive(Default)]
struct TextDetections {
    rules: Vec<PrivacyRegion>,
    entities: Vec<NerMatch>,
    status: DetectorStatus,
}

/// Lifetime is one frozen selection. Cached values contain detections and OCR blocks only.
#[derive(Default)]
pub struct PrivacyScan {
    ocr: Option<Vec<OcrBlock>>,
    chat: Option<VisualChatDetections>,
    text: Option<TextDetections>,
    faces: Option<DetectorResult>,
}

impl PrivacyScan {
    pub fn scan(
        &mut self,
        image: Option<PrivacyImage<'_>>,
        data_dir: &Path,
        bundled_packs_dir: Option<&Path>,
        options: PrivacyDetectOptions,
    ) -> PrivacyScanResult {
        if !options.include_text && !options.include_avatars {
            return PrivacyScanResult::default();
        }

        let missing_pixels = self.ocr.is_none()
            || self.chat.is_none()
            || (options.include_avatars && self.faces.is_none());
        if image.is_none() && missing_pixels {
            return PrivacyScanResult {
                needs_pixels: true,
                ..PrivacyScanResult::default()
            };
        }

        #[cfg(debug_assertions)]
        let start = Instant::now();
        let mut temporary_chat = None;
        let mut temporary_faces = None;
        std::thread::scope(|scope| {
            let face_worker = image
                .filter(|_| options.include_avatars && self.faces.is_none())
                .map(|pixels| scope.spawn(move || scan_faces(pixels, data_dir, bundled_packs_dir)));
            let chat_worker = image.filter(|_| self.chat.is_none()).map(|pixels| {
                scope.spawn(move || {
                    let prepared = trace_stage("avatar_candidates", || {
                        privacy_avatar::prepare_visual_chat(pixels)
                    });
                    (pixels, prepared)
                })
            });

            if let Some(pixels) = image.filter(|_| self.ocr.is_none()) {
                let recognized = trace_stage("ocr", || {
                    recognize_privacy_image(pixels, data_dir, bundled_packs_dir)
                });
                self.ocr = match recognized {
                    Ok(blocks) => Some(blocks),
                    Err(err) => {
                        eprintln!("[privacy-ocr] {err}");
                        None
                    }
                };
            }

            let blocks = self.ocr.as_deref().unwrap_or_default();
            let (text, chat) = std::thread::scope(|scope| {
                let text_worker = (options.include_text
                    && self.ocr.is_some()
                    && self
                        .text
                        .as_ref()
                        .is_none_or(|text| text.status == DetectorStatus::Failed))
                .then(|| scope.spawn(|| scan_text(blocks, data_dir, bundled_packs_dir)));
                let chat =
                    chat_worker
                        .and_then(|worker| worker.join().ok())
                        .map(|(pixels, prepared)| {
                            trace_stage("avatar_context", || {
                                privacy_avatar::detect_visual_chat_elements(
                                    pixels, prepared, blocks,
                                )
                            })
                        });
                let text = text_worker.map(|worker| {
                    worker.join().unwrap_or_else(|_| TextDetections {
                        rules: collect_rule_regions(blocks),
                        status: DetectorStatus::Failed,
                        ..TextDetections::default()
                    })
                });
                (text, chat)
            });

            if let Some(text) = text {
                self.text = Some(text);
            }
            if self.ocr.is_some() {
                if chat.is_some() {
                    self.chat = chat;
                }
            } else {
                temporary_chat = chat;
            }
            if let Some(worker) = face_worker {
                let faces = worker.join().unwrap_or_else(|_| DetectorResult {
                    status: DetectorStatus::Failed,
                    ..DetectorResult::default()
                });
                if faces.status == DetectorStatus::Failed {
                    temporary_faces = Some(faces);
                } else {
                    self.faces = Some(faces);
                }
            }
        });

        let chat = self.chat.as_ref().or(temporary_chat.as_ref());
        let faces = self.faces.as_ref().or(temporary_faces.as_ref());
        let mut result = PrivacyScanResult {
            ocr: if self.ocr.is_some() {
                DetectorStatus::Completed
            } else {
                DetectorStatus::Failed
            },
            chat: if chat.is_some() {
                DetectorStatus::Completed
            } else {
                DetectorStatus::Failed
            },
            ..PrivacyScanResult::default()
        };
        if options.include_text {
            if let Some(chat) = chat {
                result.regions.extend_from_slice(&chat.chat_names);
            }
            if let (Some(blocks), Some(text)) = (&self.ocr, &self.text) {
                result.ner = text.status;
                result.regions.extend_from_slice(&text.rules);
                trace_stage("text_regions", || {
                    append_mention_and_entity_regions(
                        blocks,
                        chat.map(|chat| chat.sender_names.as_slice())
                            .unwrap_or_default(),
                        &text.entities,
                        &mut result.regions,
                    );
                });
            }
        }
        if options.include_avatars {
            if let Some(chat) = chat {
                result.regions.extend_from_slice(&chat.avatars);
            }
            if let Some(faces) = faces {
                result.faces = faces.status;
                result.regions.extend_from_slice(&faces.regions);
            }
        }
        result.regions = trace_stage("merge", || merge_overlapping_regions(result.regions));
        #[cfg(debug_assertions)]
        eprintln!(
            "[privacy] {}ms pixels={} ocr={:?} ner={:?} chat={:?} faces={:?} regions={}",
            start.elapsed().as_millis(),
            image.is_some(),
            result.ocr,
            result.ner,
            result.chat,
            result.faces,
            result.regions.len()
        );
        result
    }
}

fn scan_text(blocks: &[OcrBlock], data_dir: &Path, bundled: Option<&Path>) -> TextDetections {
    let rules = trace_stage("text_rules", || collect_rule_regions(blocks));
    let mut text = TextDetections {
        rules,
        ..TextDetections::default()
    };
    if blocks.is_empty() {
        return text;
    }

    text.status = match trace_stage("ner", || {
        privacy_ner::detect_entities(blocks, data_dir, bundled)
    }) {
        Ok(Some(detections)) => {
            text.entities = detections.matches;
            if detections.failed {
                DetectorStatus::Failed
            } else {
                DetectorStatus::Completed
            }
        }
        Ok(None) => DetectorStatus::Unavailable,
        Err(err) => {
            eprintln!("[privacy-ner] {err}");
            DetectorStatus::Failed
        }
    };
    text
}

fn append_mention_and_entity_regions(
    blocks: &[OcrBlock],
    sender_names: &[String],
    entities: &[NerMatch],
    regions: &mut Vec<PrivacyRegion>,
) {
    let mentions: Vec<_> = blocks
        .iter()
        .map(|block| mention_ranges(block, sender_names))
        .collect();
    for (block, ranges) in blocks.iter().zip(&mentions) {
        regions.extend(ranges.iter().map(|range| {
            region_for_bytes(
                block,
                &block.text,
                range.start,
                range.end,
                PrivacyKind::Person,
            )
        }));
    }

    for entity in entities {
        let block = &blocks[entity.block_idx];
        if entity.kind == PrivacyKind::Person
            && mentions[entity.block_idx]
                .iter()
                .any(|range| range.start < entity.end && entity.start < range.end)
        {
            // A model span that crosses a mention boundary may include adjacent message text.
            continue;
        }
        regions.push(region_for_bytes(
            block,
            &block.text,
            entity.start,
            entity.end,
            entity.kind,
        ));
    }
}

fn scan_faces(image: PrivacyImage<'_>, data_dir: &Path, bundled: Option<&Path>) -> DetectorResult {
    let yunet = trace_stage("yunet", || {
        crate::privacy_face_onnx::detect_faces(image, data_dir, bundled)
    });
    #[cfg(target_os = "macos")]
    let native = trace_stage("vision_faces", || {
        privacy_avatar::detect_os_face_regions(image)
    });
    #[cfg(not(target_os = "macos"))]
    let native = privacy_avatar::detect_os_face_regions(image);
    let mut result = DetectorResult {
        regions: Vec::new(),
        status: DetectorStatus::Unavailable,
    };
    for provider in [yunet, native] {
        match provider {
            Ok(Some(regions)) => {
                result.regions.extend(regions);
                result.status = DetectorStatus::Completed;
            }
            Ok(None) => {}
            Err(err) => {
                eprintln!("[privacy-face] {err}");
                if result.status != DetectorStatus::Completed {
                    result.status = DetectorStatus::Failed;
                }
            }
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    fn region(kind: PrivacyKind, x: f64) -> PrivacyRegion {
        PrivacyRegion {
            x,
            y: 0.2,
            width: 0.1,
            height: 0.1,
            kind,
        }
    }

    #[test]
    fn rejects_invalid_bgra_dimensions_or_short_buffer() {
        assert!(PrivacyImage::from_bgra(&[0; 7], 2, 1).is_err());
        assert!(PrivacyImage::byte_len(u32::MAX, u32::MAX).is_err());
        assert!(PrivacyImage::byte_len(0, 1).is_err());
        let pixels = PrivacyImage::from_bgra(&[2, 4, 8, 0], 1, 1).unwrap();
        assert_eq!(pixels.to_rgba().into_raw(), vec![8, 4, 2, 255]);
    }

    #[test]
    fn reuses_text_and_chat_when_the_user_adds_avatar_detection() {
        let mut scan = PrivacyScan {
            ocr: Some(Vec::new()),
            chat: Some(VisualChatDetections::default()),
            text: Some(TextDetections {
                rules: vec![region(PrivacyKind::Email, 0.2)],
                status: DetectorStatus::Completed,
                ..TextDetections::default()
            }),
            faces: None,
        };
        let dir = Path::new("");
        let text_only = PrivacyDetectOptions {
            include_text: true,
            include_avatars: false,
        };
        let all = PrivacyDetectOptions::default();

        let text = scan.scan(None, dir, None, text_only);
        assert!(!text.needs_pixels);
        assert_eq!(text.regions.len(), 1);
        assert_eq!(text.faces, DetectorStatus::Skipped);
        assert!(scan.scan(None, dir, None, all).needs_pixels);

        scan.faces = Some(DetectorResult {
            regions: vec![region(PrivacyKind::Avatar, 0.6)],
            status: DetectorStatus::Completed,
        });
        let all = scan.scan(None, dir, None, all);
        assert!(!all.needs_pixels);
        assert_eq!(all.regions.len(), 2);
        let avatars_only = PrivacyDetectOptions {
            include_text: false,
            include_avatars: true,
        };
        let avatars = scan.scan(None, dir, None, avatars_only);
        assert_eq!(avatars.regions, vec![region(PrivacyKind::Avatar, 0.6)]);
        assert_eq!(avatars.ner, DetectorStatus::Skipped);
    }

    #[test]
    fn resolved_mentions_prevent_ner_from_extending_into_chat_body() {
        use crate::translate::ocr::OcrSpan;
        let mut scan = PrivacyScan {
            ocr: Some(vec![OcrBlock {
                text: "@River Stone 请看 Ada".into(),
                x: 0.1,
                y: 0.2,
                width: 0.66,
                height: 0.04,
                bg_color: "transparent".into(),
                text_color: "transparent".into(),
                spans: [
                    (0, 6, 0.10, 0.10),
                    (7, 12, 0.23, 0.11),
                    (13, 19, 0.41, 0.20),
                    (20, 23, 0.66, 0.10),
                ]
                .into_iter()
                .map(|(start, end, x, width)| OcrSpan {
                    start,
                    end,
                    x,
                    y: 0.2,
                    width,
                    height: 0.04,
                })
                .collect(),
            }]),
            chat: Some(VisualChatDetections {
                sender_names: vec!["River Stone".into()],
                ..VisualChatDetections::default()
            }),
            text: Some(TextDetections {
                entities: vec![
                    NerMatch {
                        block_idx: 0,
                        start: 7,
                        end: 19,
                        kind: PrivacyKind::Person,
                    },
                    NerMatch {
                        block_idx: 0,
                        start: 20,
                        end: 23,
                        kind: PrivacyKind::Person,
                    },
                ],
                status: DetectorStatus::Completed,
                ..TextDetections::default()
            }),
            ..PrivacyScan::default()
        };
        let options = PrivacyDetectOptions {
            include_text: true,
            include_avatars: false,
        };
        let result = scan.scan(None, Path::new(""), None, options);
        assert_eq!(result.regions.len(), 2);
        let mention = &result.regions[0];
        assert!((mention.x - 0.10).abs() < 1e-9);
        assert!((mention.x + mention.width - 0.34).abs() < 1e-9);
        assert!((result.regions[1].x - 0.66).abs() < 1e-9);
    }

    #[test]
    fn reports_missing_face_engine_even_when_there_are_no_regions() {
        let mut scan = PrivacyScan {
            ocr: Some(Vec::new()),
            chat: Some(VisualChatDetections::default()),
            faces: Some(DetectorResult {
                regions: Vec::new(),
                status: DetectorStatus::Unavailable,
            }),
            ..PrivacyScan::default()
        };
        let options = PrivacyDetectOptions {
            include_text: false,
            include_avatars: true,
        };
        let result = scan.scan(None, Path::new(""), None, options);
        assert!(!result.needs_pixels);
        assert!(result.regions.is_empty());
        assert_eq!(result.faces, DetectorStatus::Unavailable);
        assert_eq!(result.chat, DetectorStatus::Completed);
    }
}
