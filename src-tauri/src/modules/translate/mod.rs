pub mod google;
pub mod ocr;
pub mod volcengine;

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use image::RgbaImage;
use reqwest::Client;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslatorPluginMeta {
    pub id: String,
    pub name: String,
    pub description: String,
    pub requires_api_key: bool,
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VolcengineConfig {
    pub access_key_id: String,
    pub secret_access_key: String,
    pub region: String,
    pub version: String,
}

impl Default for VolcengineConfig {
    fn default() -> Self {
        Self {
            access_key_id: String::new(),
            secret_access_key: String::new(),
            region: "cn-beijing".to_string(),
            version: "2020-06-01".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateSettings {
    pub active_provider: String,
    /// "auto" (ZH <-> EN), "zh-CN", "en", "ja", "ko", etc.
    pub default_target_lang: String,
    pub volcengine: VolcengineConfig,
}

impl Default for TranslateSettings {
    fn default() -> Self {
        Self {
            active_provider: "google-free".to_string(),
            default_target_lang: "auto".to_string(),
            volcengine: VolcengineConfig::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateRequest {
    pub text: String,
    pub source_lang: Option<String>,
    pub target_lang: Option<String>,
    pub provider_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateResponse {
    pub provider_id: String,
    pub translated_text: String,
    pub detected_source_lang: Option<String>,
    pub resolved_target_lang: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslatedBlock {
    pub original: String,
    pub translated: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub bg_color: String,
    pub text_color: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImageTranslateResult {
    pub image_data_url: String,
    pub image_width: u32,
    pub image_height: u32,
    pub provider_id: String,
    pub detected_source_lang: Option<String>,
    pub resolved_target_lang: String,
    pub blocks: Vec<TranslatedBlock>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PendingTranslatePayload {
    Text {
        text: String,
    },
    ImageLoading {
        job_id: u64,
        image_data_url: String,
        image_width: u32,
        image_height: u32,
    },
    Image {
        job_id: u64,
        result: ImageTranslateResult,
    },
    ImageError {
        job_id: u64,
        message: String,
    },
    Error {
        message: String,
    },
}

pub(crate) struct TranslateOutput {
    pub translated_text: String,
    pub detected_source_lang: Option<String>,
}

pub(crate) struct BatchTranslateOutput {
    pub translations: Vec<String>,
    pub detected_source_lang: Option<String>,
}

pub struct TranslateManager {
    settings_path: PathBuf,
    settings: RwLock<TranslateSettings>,
    pending_payload: Mutex<Option<PendingTranslatePayload>>,
    latest_image_job: AtomicU64,
    client: Client,
}

impl TranslateManager {
    pub fn new(data_dir: &Path) -> Result<Arc<Self>, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let settings_path = data_dir.join("translate_settings.json");

        let settings = if settings_path.exists() {
            fs::read_to_string(&settings_path)
                .ok()
                .and_then(|s| serde_json::from_str::<TranslateSettings>(&s).ok())
                .unwrap_or_default()
        } else {
            TranslateSettings::default()
        };

        let client = Client::builder()
            .timeout(Duration::from_secs(15))
            .user_agent("PinClip/0.1")
            .build()
            .map_err(|e| format!("Failed to create HTTP client: {e}"))?;

        Ok(Arc::new(Self {
            settings_path,
            settings: RwLock::new(settings),
            pending_payload: Mutex::new(None),
            latest_image_job: AtomicU64::new(0),
            client,
        }))
    }

    pub fn next_image_job(&self) -> u64 {
        self.latest_image_job.fetch_add(1, Ordering::SeqCst) + 1
    }

    pub fn is_latest_image_job(&self, job_id: u64) -> bool {
        self.latest_image_job.load(Ordering::SeqCst) == job_id
    }

    pub fn set_pending(&self, payload: PendingTranslatePayload) {
        if let Ok(mut guard) = self.pending_payload.lock() {
            *guard = Some(payload);
        }
    }

    pub fn take_pending(&self) -> Option<PendingTranslatePayload> {
        self.pending_payload
            .lock()
            .ok()
            .and_then(|mut guard| guard.take())
    }

    pub fn get_settings(&self) -> TranslateSettings {
        self.settings
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn save_settings(&self, next: TranslateSettings) -> Result<TranslateSettings, String> {
        let json =
            serde_json::to_string_pretty(&next).map_err(|e| format!("序列化配置失败: {e}"))?;
        fs::write(&self.settings_path, json).map_err(|e| format!("写入翻译配置失败: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&self.settings_path, fs::Permissions::from_mode(0o600));
        }
        if let Ok(mut guard) = self.settings.write() {
            *guard = next.clone();
        }
        Ok(next)
    }

    pub fn list_plugins(&self) -> Vec<TranslatorPluginMeta> {
        let cfg = self.get_settings();
        let volc_ready = !cfg.volcengine.access_key_id.trim().is_empty()
            && !cfg.volcengine.secret_access_key.trim().is_empty();

        vec![
            TranslatorPluginMeta {
                id: "google-free".to_string(),
                name: "Google 翻译 (免费)".to_string(),
                description: "开箱即用，无需 API Key".to_string(),
                requires_api_key: false,
                enabled: true,
            },
            TranslatorPluginMeta {
                id: "volcengine".to_string(),
                name: "火山引擎机器翻译".to_string(),
                description: "官方 TranslateText 接口（HMAC-SHA256 签名，原生批量翻译）"
                    .to_string(),
                requires_api_key: true,
                enabled: volc_ready,
            },
        ]
    }

    pub async fn translate(&self, req: TranslateRequest) -> Result<TranslateResponse, String> {
        let text = req.text.trim();
        if text.is_empty() {
            return Err("请输入待翻译内容".to_string());
        }

        let cfg = self.get_settings();
        let provider_id = req
            .provider_id
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| cfg.active_provider.clone());
        let raw_target = req
            .target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| cfg.default_target_lang.clone());
        let resolved_target = resolve_target_lang(&raw_target, text);

        let texts = vec![text.to_string()];
        let batch = self
            .dispatch_batch(
                &provider_id,
                &cfg,
                &texts,
                req.source_lang.as_deref(),
                &resolved_target,
            )
            .await?;

        let translated_text = batch.translations.into_iter().next().unwrap_or_default();
        Ok(TranslateResponse {
            provider_id,
            translated_text,
            detected_source_lang: batch.detected_source_lang,
            resolved_target_lang: resolved_target,
        })
    }

    pub async fn translate_image(
        &self,
        img: RgbaImage,
        png_bytes: Vec<u8>,
        image_data_url: String,
        provider_id: Option<String>,
        target_lang: Option<String>,
    ) -> Result<ImageTranslateResult, String> {
        let img_width = img.width();
        let img_height = img.height();

        let ocr_blocks = tokio::task::spawn_blocking(move || ocr::recognize_image(&img, &png_bytes))
            .await
            .map_err(|e| format!("OCR 后台任务异常: {e}"))??;

        let cfg = self.get_settings();
        let resolved_provider = provider_id
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| cfg.active_provider.clone());
        let raw_target = target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| cfg.default_target_lang.clone());

        if ocr_blocks.is_empty() {
            return Ok(ImageTranslateResult {
                image_data_url,
                image_width: img_width,
                image_height: img_height,
                provider_id: resolved_provider,
                detected_source_lang: None,
                resolved_target_lang: raw_target,
                blocks: Vec::new(),
            });
        }

        let joined_sample: String = ocr_blocks
            .iter()
            .map(|b| b.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let resolved_target = resolve_target_lang(&raw_target, &joined_sample);

        let texts: Vec<String> = ocr_blocks.iter().map(|b| b.text.clone()).collect();
        let batch = self
            .dispatch_batch(&resolved_provider, &cfg, &texts, None, &resolved_target)
            .await?;

        let blocks = ocr_blocks
            .into_iter()
            .zip(batch.translations)
            .map(|(b, translated)| TranslatedBlock {
                original: b.text,
                translated,
                x: b.x,
                y: b.y,
                width: b.width,
                height: b.height,
                bg_color: b.bg_color,
                text_color: b.text_color,
            })
            .collect();

        Ok(ImageTranslateResult {
            image_data_url,
            image_width: img_width,
            image_height: img_height,
            provider_id: resolved_provider,
            detected_source_lang: batch.detected_source_lang,
            resolved_target_lang: resolved_target,
            blocks,
        })
    }

    pub async fn retranslate_blocks(
        &self,
        blocks: Vec<TranslatedBlock>,
        provider_id: Option<String>,
        target_lang: Option<String>,
    ) -> Result<(Vec<TranslatedBlock>, String, Option<String>, String), String> {
        let cfg = self.get_settings();
        let resolved_provider = provider_id
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| cfg.active_provider.clone());
        let raw_target = target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| cfg.default_target_lang.clone());

        if blocks.is_empty() {
            return Ok((blocks, resolved_provider, None, raw_target));
        }

        let joined_sample: String = blocks
            .iter()
            .map(|b| b.original.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let resolved_target = resolve_target_lang(&raw_target, &joined_sample);
        let texts: Vec<String> = blocks.iter().map(|b| b.original.clone()).collect();

        let batch = self
            .dispatch_batch(&resolved_provider, &cfg, &texts, None, &resolved_target)
            .await?;

        let updated = blocks
            .into_iter()
            .zip(batch.translations)
            .map(|(mut b, translated)| {
                b.translated = translated;
                b
            })
            .collect();

        Ok((
            updated,
            resolved_provider,
            batch.detected_source_lang,
            resolved_target,
        ))
    }

    pub async fn test_provider(&self, provider_id: &str) -> Result<TranslateResponse, String> {
        self.translate(TranslateRequest {
            text: "Hello, PinClip!".to_string(),
            source_lang: Some("en".to_string()),
            target_lang: Some("zh-CN".to_string()),
            provider_id: Some(provider_id.to_string()),
        })
        .await
    }

    async fn dispatch_batch(
        &self,
        provider_id: &str,
        cfg: &TranslateSettings,
        texts: &[String],
        source_lang: Option<&str>,
        target_lang: &str,
    ) -> Result<BatchTranslateOutput, String> {
        match provider_id {
            "volcengine" => {
                volcengine::translate_batch(
                    &self.client,
                    &cfg.volcengine,
                    texts,
                    source_lang,
                    target_lang,
                )
                .await
            }
            "google-free" => {
                google::translate_batch(&self.client, texts, source_lang, target_lang).await
            }
            other => Err(format!("未知翻译插件: {other}")),
        }
    }
}

/// Resolves `"auto"` target language: Chinese text -> English, otherwise -> Simplified Chinese.
pub fn resolve_target_lang(requested: &str, sample_text: &str) -> String {
    if requested != "auto" && !requested.trim().is_empty() {
        return requested.to_string();
    }
    let mut cjk = 0usize;
    let mut total = 0usize;
    for ch in sample_text.chars() {
        if ch.is_whitespace() || ch.is_ascii_punctuation() {
            continue;
        }
        total += 1;
        if ('\u{4E00}'..='\u{9FFF}').contains(&ch) || ('\u{3400}'..='\u{4DBF}').contains(&ch) {
            cjk += 1;
        }
    }
    if total > 0 && cjk * 5 >= total {
        "en".to_string()
    } else {
        "zh-CN".to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_resolves_zh_and_en() {
        assert_eq!(resolve_target_lang("auto", "Hello world"), "zh-CN");
        assert_eq!(resolve_target_lang("auto", "你好世界 PinClip"), "en");
        assert_eq!(resolve_target_lang("ja", "Hello"), "ja");
    }
}
