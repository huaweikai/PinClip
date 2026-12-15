pub mod google;
pub mod http_adapter;
pub mod ocr;
pub mod volcengine;

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use image::RgbaImage;
use reqwest::Client;
use serde::{Deserialize, Serialize};

pub use http_adapter::CustomHttpPluginSpec;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PluginFieldType {
    Text,
    Secret,
    Select,
    Textarea,
    Boolean,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginSelectOption {
    pub label: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginFieldSpec {
    pub key: String,
    pub label: String,
    #[serde(default = "default_field_type")]
    pub field_type: PluginFieldType,
    #[serde(default)]
    pub required: bool,
    #[serde(default)]
    pub default_value: Option<String>,
    #[serde(default)]
    pub placeholder: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub options: Vec<PluginSelectOption>,
}

fn default_field_type() -> PluginFieldType {
    PluginFieldType::Text
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslatorPluginView {
    pub id: String,
    pub name: String,
    pub version: String,
    pub author: String,
    pub description: String,
    pub builtin: bool,
    pub enabled: bool,
    pub configured: bool,
    pub is_default: bool,
    pub priority: usize,
    pub config_schema: Vec<PluginFieldSpec>,
    pub config: HashMap<String, String>,
    /// Raw JSON spec for user-installed custom plugins so users can inspect/edit them.
    pub custom_spec_json: Option<String>,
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

#[derive(Debug, Clone, Deserialize)]
struct LegacyTranslateSettings {
    #[serde(default)]
    active_provider: String,
    #[serde(default)]
    default_target_lang: String,
    #[serde(default)]
    volcengine: VolcengineConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PluginStateFile {
    default_target_lang: String,
    /// Ordered list of plugin IDs; first enabled plugin is the default priority engine.
    order: Vec<String>,
    enabled: HashMap<String, bool>,
    configs: HashMap<String, HashMap<String, String>>,
}

impl Default for PluginStateFile {
    fn default() -> Self {
        let mut enabled = HashMap::new();
        enabled.insert("google-free".to_string(), true);
        enabled.insert("volcengine".to_string(), false);
        Self {
            default_target_lang: "auto".to_string(),
            order: vec!["google-free".to_string(), "volcengine".to_string()],
            enabled,
            configs: HashMap::new(),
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

pub struct TranslateOutput {
    pub translated_text: String,
    pub detected_source_lang: Option<String>,
}

pub struct BatchTranslateOutput {
    pub translations: Vec<String>,
    pub detected_source_lang: Option<String>,
}

struct RegistryData {
    state: PluginStateFile,
    custom_plugins: HashMap<String, CustomHttpPluginSpec>,
}

pub struct TranslateManager {
    state_path: PathBuf,
    plugins_dir: PathBuf,
    registry: RwLock<RegistryData>,
    pending_payload: Mutex<Option<PendingTranslatePayload>>,
    latest_image_job: AtomicU64,
    client: Client,
}

impl TranslateManager {
    pub fn new(data_dir: &Path) -> Result<Arc<Self>, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let plugins_dir = data_dir.join("plugins");
        fs::create_dir_all(&plugins_dir)
            .map_err(|e| format!("Failed to create plugins dir: {e}"))?;

        let state_path = data_dir.join("plugin_state.json");
        let legacy_path = data_dir.join("translate_settings.json");

        let mut state = if state_path.exists() {
            fs::read_to_string(&state_path)
                .ok()
                .and_then(|s| serde_json::from_str::<PluginStateFile>(&s).ok())
                .unwrap_or_default()
        } else if legacy_path.exists() {
            migrate_legacy_settings(&legacy_path)
        } else {
            PluginStateFile::default()
        };

        let custom_plugins = load_custom_plugins_from_dir(&plugins_dir);
        sync_order_with_known(&mut state, &custom_plugins);

        let client = Client::builder()
            .timeout(Duration::from_secs(20))
            .user_agent("PinClip/0.1")
            .build()
            .map_err(|e| format!("Failed to create HTTP client: {e}"))?;

        let manager = Arc::new(Self {
            state_path,
            plugins_dir,
            registry: RwLock::new(RegistryData {
                state,
                custom_plugins,
            }),
            pending_payload: Mutex::new(None),
            latest_image_job: AtomicU64::new(0),
            client,
        });

        // Persist migrated state once if needed.
        if !manager.state_path.exists() {
            let _ = manager.persist_current_state();
        }

        Ok(manager)
    }

    pub fn plugins_dir_string(&self) -> String {
        self.plugins_dir.to_string_lossy().to_string()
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

    /// Discards any pending payload and invalidates in-flight image translation jobs
    /// when the translate window is closed, freeing buffered base64 images immediately.
    pub fn cancel_pending(&self) {
        self.latest_image_job.fetch_add(1, Ordering::SeqCst);
        if let Ok(mut guard) = self.pending_payload.lock() {
            *guard = None;
        }
    }

    pub fn get_default_target_lang(&self) -> String {
        self.registry
            .read()
            .map(|r| r.state.default_target_lang.clone())
            .unwrap_or_else(|_| "auto".to_string())
    }

    pub fn reload_custom_plugins(&self) -> Result<Vec<TranslatorPluginView>, String> {
        let loaded = load_custom_plugins_from_dir(&self.plugins_dir);
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            reg.custom_plugins = loaded;
            let customs = reg.custom_plugins.clone();
            sync_order_with_known(&mut reg.state, &customs);
        }
        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    pub fn list_plugins(&self) -> Vec<TranslatorPluginView> {
        let reg = match self.registry.read() {
            Ok(g) => g,
            Err(_) => return Vec::new(),
        };

        let mut views = Vec::new();
        let mut default_assigned = false;

        for (priority, id) in reg.state.order.iter().enumerate() {
            let enabled = *reg.state.enabled.get(id).unwrap_or(&false);
            let cfg_map = reg.state.configs.get(id).cloned().unwrap_or_default();

            if let Some(meta) = builtin_plugin_meta(id) {
                let configured = is_schema_configured(&meta.config_schema, &cfg_map);
                let is_default = if !default_assigned && enabled {
                    default_assigned = true;
                    true
                } else {
                    false
                };
                views.push(TranslatorPluginView {
                    id: meta.id,
                    name: meta.name,
                    version: meta.version,
                    author: meta.author,
                    description: meta.description,
                    builtin: true,
                    enabled,
                    configured,
                    is_default,
                    priority,
                    config_schema: meta.config_schema,
                    config: cfg_map,
                    custom_spec_json: None,
                });
            } else if let Some(spec) = reg.custom_plugins.get(id) {
                let configured = is_schema_configured(&spec.config_schema, &cfg_map);
                let is_default = if !default_assigned && enabled {
                    default_assigned = true;
                    true
                } else {
                    false
                };
                let custom_spec_json = serde_json::to_string_pretty(spec).ok();
                views.push(TranslatorPluginView {
                    id: spec.id.clone(),
                    name: spec.name.clone(),
                    version: spec.version.clone(),
                    author: if spec.author.is_empty() {
                        "Custom".to_string()
                    } else {
                        spec.author.clone()
                    },
                    description: spec.description.clone(),
                    builtin: false,
                    enabled,
                    configured,
                    is_default,
                    priority,
                    config_schema: spec.config_schema.clone(),
                    config: cfg_map,
                    custom_spec_json,
                });
            }
        }

        views
    }

    pub fn set_plugin_enabled(&self, id: &str, enabled: bool) -> Result<Vec<TranslatorPluginView>, String> {
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            if !reg.state.order.iter().any(|x| x == id) {
                return Err(format!("未找到插件: {id}"));
            }
            reg.state.enabled.insert(id.to_string(), enabled);
        }
        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    pub fn set_plugin_default(&self, id: &str) -> Result<Vec<TranslatorPluginView>, String> {
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            let pos = reg
                .state
                .order
                .iter()
                .position(|x| x == id)
                .ok_or_else(|| format!("未找到插件: {id}"))?;
            let item = reg.state.order.remove(pos);
            reg.state.order.insert(0, item);
            reg.state.enabled.insert(id.to_string(), true);
        }
        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    pub fn move_plugin(
        &self,
        id: &str,
        direction: &str,
    ) -> Result<Vec<TranslatorPluginView>, String> {
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            let pos = reg
                .state
                .order
                .iter()
                .position(|x| x == id)
                .ok_or_else(|| format!("未找到插件: {id}"))?;
            match direction {
                "up" if pos > 0 => reg.state.order.swap(pos, pos - 1),
                "down" if pos + 1 < reg.state.order.len() => reg.state.order.swap(pos, pos + 1),
                _ => {}
            }
        }
        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    pub fn save_plugin_config(
        &self,
        id: &str,
        values: HashMap<String, String>,
    ) -> Result<Vec<TranslatorPluginView>, String> {
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            if !reg.state.order.iter().any(|x| x == id) {
                return Err(format!("未找到插件: {id}"));
            }
            reg.state.configs.insert(id.to_string(), values.clone());

            // Auto-enable once required fields are satisfied if previously disabled.
            let schema = if let Some(meta) = builtin_plugin_meta(id) {
                Some(meta.config_schema)
            } else {
                reg.custom_plugins.get(id).map(|s| s.config_schema.clone())
            };
            if let Some(s) = schema {
                let has_required = s.iter().any(|f| f.required);
                if has_required && is_schema_configured(&s, &values) {
                    reg.state.enabled.insert(id.to_string(), true);
                }
            }
        }
        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    pub fn install_custom_plugin(&self, spec_json: &str) -> Result<Vec<TranslatorPluginView>, String> {
        let mut spec: CustomHttpPluginSpec =
            serde_json::from_str(spec_json).map_err(|e| format!("插件 JSON 格式错误: {e}"))?;
        spec.id = spec.id.trim().to_string();
        spec.name = spec.name.trim().to_string();
        spec.validate()?;

        let file_path = self.plugins_dir.join(format!("{}.json", spec.id));
        let pretty =
            serde_json::to_string_pretty(&spec).map_err(|e| format!("序列化插件失败: {e}"))?;
        fs::write(&file_path, pretty).map_err(|e| format!("写入插件文件失败: {e}"))?;

        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            let id = spec.id.clone();
            reg.custom_plugins.insert(id.clone(), spec);
            if !reg.state.order.iter().any(|x| x == &id) {
                reg.state.order.push(id.clone());
            }
            reg.state.enabled.entry(id).or_insert(true);
        }

        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    pub fn delete_custom_plugin(&self, id: &str) -> Result<Vec<TranslatorPluginView>, String> {
        if builtin_plugin_meta(id).is_some() {
            return Err("内置插件不可删除，你可以选择禁用它".to_string());
        }
        if id.is_empty()
            || !id
                .chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
        {
            return Err(format!("无效的插件 id: {id}"));
        }

        let file_path = self.plugins_dir.join(format!("{id}.json"));
        if file_path.exists() {
            let _ = fs::remove_file(&file_path);
        }

        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            reg.custom_plugins.remove(id);
            reg.state.order.retain(|x| x != id);
            reg.state.enabled.remove(id);
            reg.state.configs.remove(id);
        }

        self.persist_current_state()?;
        Ok(self.list_plugins())
    }

    fn persist_current_state(&self) -> Result<(), String> {
        let state = self
            .registry
            .read()
            .map(|r| r.state.clone())
            .map_err(|_| "Plugin registry lock poisoned")?;
        let json =
            serde_json::to_string_pretty(&state).map_err(|e| format!("序列化插件状态失败: {e}"))?;
        fs::write(&self.state_path, json).map_err(|e| format!("写入插件状态失败: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&self.state_path, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    fn resolve_provider_id(&self, requested: Option<String>) -> Result<String, String> {
        if let Some(id) = requested.filter(|s| !s.trim().is_empty()) {
            return Ok(id);
        }
        let plugins = self.list_plugins();
        // Strictly honor the highest-priority enabled (default) plugin.
        // Never silently fall back to another engine (such as Google Free) if the default
        // plugin is missing API credentials; surface its clear config error instead.
        if let Some(p) = plugins.iter().find(|p| p.is_default) {
            return Ok(p.id.clone());
        }
        if let Some(p) = plugins.iter().find(|p| p.enabled) {
            return Ok(p.id.clone());
        }
        Err("当前没有已启用的翻译插件，请前往「设置 → 翻译插件」启用至少一个插件".to_string())
    }

    pub async fn translate(&self, req: TranslateRequest) -> Result<TranslateResponse, String> {
        let text = req.text.trim();
        if text.is_empty() {
            return Err("请输入待翻译内容".to_string());
        }

        let provider_id = self.resolve_provider_id(req.provider_id)?;
        let raw_target = req
            .target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.get_default_target_lang());
        let resolved_target = resolve_target_lang(&raw_target, text);

        let texts = vec![text.to_string()];
        let batch = self
            .dispatch_batch(
                &provider_id,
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

        let resolved_provider = self.resolve_provider_id(provider_id)?;
        let raw_target = target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.get_default_target_lang());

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
            .dispatch_batch(&resolved_provider, &texts, None, &resolved_target)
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
        let resolved_provider = self.resolve_provider_id(provider_id)?;
        let raw_target = target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.get_default_target_lang());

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
            .dispatch_batch(&resolved_provider, &texts, None, &resolved_target)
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
        texts: &[String],
        source_lang: Option<&str>,
        target_lang: &str,
    ) -> Result<BatchTranslateOutput, String> {
        let (cfg_map, custom_spec) = {
            let reg = self
                .registry
                .read()
                .map_err(|_| "Plugin registry lock poisoned")?;
            let cfg_map = reg
                .state
                .configs
                .get(provider_id)
                .cloned()
                .unwrap_or_default();
            let custom_spec = reg.custom_plugins.get(provider_id).cloned();
            (cfg_map, custom_spec)
        };

        match provider_id {
            "google-free" => {
                google::translate_batch(&self.client, texts, source_lang, target_lang).await
            }
            "volcengine" => {
                let volc_cfg = VolcengineConfig {
                    access_key_id: cfg_map.get("access_key_id").cloned().unwrap_or_default(),
                    secret_access_key: cfg_map
                        .get("secret_access_key")
                        .cloned()
                        .unwrap_or_default(),
                    region: cfg_map
                        .get("region")
                        .filter(|s| !s.trim().is_empty())
                        .cloned()
                        .unwrap_or_else(|| "cn-beijing".to_string()),
                    version: cfg_map
                        .get("version")
                        .filter(|s| !s.trim().is_empty())
                        .cloned()
                        .unwrap_or_else(|| "2020-06-01".to_string()),
                };
                volcengine::translate_batch(
                    &self.client,
                    &volc_cfg,
                    texts,
                    source_lang,
                    target_lang,
                )
                .await
            }
            _ => {
                let spec = custom_spec
                    .ok_or_else(|| format!("未找到翻译插件: {provider_id}"))?;
                http_adapter::translate_batch(
                    &self.client,
                    &spec,
                    &cfg_map,
                    texts,
                    source_lang,
                    target_lang,
                )
                .await
            }
        }
    }
}

struct BuiltinMeta {
    id: String,
    name: String,
    version: String,
    author: String,
    description: String,
    config_schema: Vec<PluginFieldSpec>,
}

fn builtin_plugin_meta(id: &str) -> Option<BuiltinMeta> {
    match id {
        "google-free" => Some(BuiltinMeta {
            id: "google-free".to_string(),
            name: "Google 翻译 (免费)".to_string(),
            version: "1.0.0".to_string(),
            author: "PinClip".to_string(),
            description: "开箱即用，无需 API Key".to_string(),
            config_schema: Vec::new(),
        }),
        "volcengine" => Some(BuiltinMeta {
            id: "volcengine".to_string(),
            name: "火山引擎机器翻译".to_string(),
            version: "1.0.0".to_string(),
            author: "PinClip".to_string(),
            description: "官方 TranslateText 接口（HMAC-SHA256 签名，原生批量翻译）".to_string(),
            config_schema: vec![
                PluginFieldSpec {
                    key: "access_key_id".to_string(),
                    label: "AccessKey ID".to_string(),
                    field_type: PluginFieldType::Text,
                    required: true,
                    default_value: None,
                    placeholder: Some("AKLT...".to_string()),
                    description: Some("火山引擎控制台 → 访问控制 → 密钥管理获取".to_string()),
                    options: Vec::new(),
                },
                PluginFieldSpec {
                    key: "secret_access_key".to_string(),
                    label: "SecretAccessKey".to_string(),
                    field_type: PluginFieldType::Secret,
                    required: true,
                    default_value: None,
                    placeholder: Some("SecretAccessKey".to_string()),
                    description: Some("仅保存在本机 0600 权限配置文件中".to_string()),
                    options: Vec::new(),
                },
                PluginFieldSpec {
                    key: "region".to_string(),
                    label: "Region".to_string(),
                    field_type: PluginFieldType::Text,
                    required: false,
                    default_value: Some("cn-beijing".to_string()),
                    placeholder: Some("cn-beijing".to_string()),
                    description: None,
                    options: Vec::new(),
                },
                PluginFieldSpec {
                    key: "version".to_string(),
                    label: "API Version".to_string(),
                    field_type: PluginFieldType::Select,
                    required: false,
                    default_value: Some("2020-06-01".to_string()),
                    placeholder: None,
                    description: None,
                    options: vec![
                        PluginSelectOption {
                            label: "2020-06-01 (通用稳定版)".to_string(),
                            value: "2020-06-01".to_string(),
                        },
                        PluginSelectOption {
                            label: "2025-03-01 (新版)".to_string(),
                            value: "2025-03-01".to_string(),
                        },
                    ],
                },
            ],
        }),
        _ => None,
    }
}

fn is_schema_configured(schema: &[PluginFieldSpec], values: &HashMap<String, String>) -> bool {
    for field in schema {
        if field.required {
            let val = values
                .get(&field.key)
                .filter(|v| !v.trim().is_empty())
                .or(field.default_value.as_ref());
            if val.map(|s| s.trim().is_empty()).unwrap_or(true) {
                return false;
            }
        }
    }
    true
}

fn load_custom_plugins_from_dir(dir: &Path) -> HashMap<String, CustomHttpPluginSpec> {
    let mut map = HashMap::new();
    let Ok(entries) = fs::read_dir(dir) else {
        return map;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(mut spec) = serde_json::from_str::<CustomHttpPluginSpec>(&raw) {
                spec.id = spec.id.trim().to_string();
                spec.name = spec.name.trim().to_string();
                if spec.validate().is_ok() {
                    map.insert(spec.id.clone(), spec);
                }
            }
        }
    }
    map
}

fn sync_order_with_known(
    state: &mut PluginStateFile,
    customs: &HashMap<String, CustomHttpPluginSpec>,
) {
    // Keep only still-existing plugins in order.
    state
        .order
        .retain(|id| builtin_plugin_meta(id).is_some() || customs.contains_key(id));

    for builtin_id in ["google-free", "volcengine"] {
        if !state.order.iter().any(|x| x == builtin_id) {
            state.order.push(builtin_id.to_string());
        }
    }

    let mut custom_ids: Vec<String> = customs.keys().cloned().collect();
    custom_ids.sort();
    for id in custom_ids {
        if !state.order.iter().any(|x| x == &id) {
            state.order.push(id.clone());
        }
        state.enabled.entry(id).or_insert(true);
    }

    state.enabled.entry("google-free".to_string()).or_insert(true);
    state.enabled.entry("volcengine".to_string()).or_insert(false);
}

fn migrate_legacy_settings(path: &Path) -> PluginStateFile {
    let mut state = PluginStateFile::default();
    let Ok(raw) = fs::read_to_string(path) else {
        return state;
    };
    let Ok(legacy) = serde_json::from_str::<LegacyTranslateSettings>(&raw) else {
        return state;
    };

    if !legacy.default_target_lang.trim().is_empty() {
        state.default_target_lang = legacy.default_target_lang;
    }

    let mut volc_map = HashMap::new();
    if !legacy.volcengine.access_key_id.trim().is_empty() {
        volc_map.insert("access_key_id".to_string(), legacy.volcengine.access_key_id);
    }
    if !legacy.volcengine.secret_access_key.trim().is_empty() {
        volc_map.insert(
            "secret_access_key".to_string(),
            legacy.volcengine.secret_access_key,
        );
    }
    if !legacy.volcengine.region.trim().is_empty() {
        volc_map.insert("region".to_string(), legacy.volcengine.region);
    }
    if !legacy.volcengine.version.trim().is_empty() {
        volc_map.insert("version".to_string(), legacy.volcengine.version);
    }

    let volc_configured = volc_map.contains_key("access_key_id")
        && volc_map.contains_key("secret_access_key");
    if !volc_map.is_empty() {
        state.configs.insert("volcengine".to_string(), volc_map);
    }
    if volc_configured {
        state.enabled.insert("volcengine".to_string(), true);
    }

    if legacy.active_provider == "volcengine" && volc_configured {
        state.order = vec!["volcengine".to_string(), "google-free".to_string()];
    }

    state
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

    #[test]
    fn installs_orders_and_deletes_custom_plugin() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_plugin_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mgr = TranslateManager::new(&dir).unwrap();

        let spec = r#"{
            "schema_version": 1,
            "id": "demo-deeplx",
            "name": "Demo DeepLX",
            "description": "Custom adapter test",
            "config_schema": [
                { "key": "endpoint", "label": "Endpoint", "field_type": "text", "required": true, "default_value": "https://example.com/translate" }
            ],
            "request": {
                "method": "POST",
                "url": "{{config.endpoint}}",
                "body": "{\"text\": {{json:text}}}"
            },
            "response": { "text_path": "data" }
        }"#;

        let list = mgr.install_custom_plugin(spec).unwrap();
        assert!(list.iter().any(|p| p.id == "demo-deeplx" && !p.builtin));

        let reordered = mgr.set_plugin_default("demo-deeplx").unwrap();
        assert_eq!(reordered[0].id, "demo-deeplx");
        assert!(reordered[0].is_default);
        assert_eq!(mgr.resolve_provider_id(None).unwrap(), "demo-deeplx");

        // Setting an unconfigured plugin (volcengine) as default must still resolve to it
        // rather than silently falling back to google-free.
        let volc_default = mgr.set_plugin_default("volcengine").unwrap();
        assert_eq!(volc_default[0].id, "volcengine");
        assert!(volc_default[0].is_default);
        assert_eq!(mgr.resolve_provider_id(None).unwrap(), "volcengine");

        let after_delete = mgr.delete_custom_plugin("demo-deeplx").unwrap();
        assert!(!after_delete.iter().any(|p| p.id == "demo-deeplx"));

        let _ = fs::remove_dir_all(dir);
    }
}
