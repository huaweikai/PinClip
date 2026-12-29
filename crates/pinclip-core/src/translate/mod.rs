pub mod google;
pub mod history;
pub mod http_adapter;
pub mod ocr;
pub mod volcengine;

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant};

use image::RgbaImage;
use reqwest::Client;
use serde::{Deserialize, Serialize};

pub use history::{TranslateHistoryItem, TranslateHistoryStore};
pub use http_adapter::{CustomHttpPluginSpec, PluginDebugLogEntry, PluginDebugLogState};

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
    /// True when the plugin uses an LLM chat/prompt body (supports Scene Modes natively).
    #[serde(default)]
    pub is_llm: bool,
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

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum TranslateScene {
    #[default]
    Standard,
    Polish,
    TechDoc,
    ExplainCode,
}

impl TranslateScene {
    pub fn instruction(self, target_lang: &str) -> Option<String> {
        match self {
            TranslateScene::Standard => None,
            TranslateScene::Polish => Some(format!(
                "Rewrite and polish the text into natural, idiomatic {target_lang} while preserving the original meaning. Output only the polished result without commentary."
            )),
            TranslateScene::TechDoc => Some(format!(
                "Translate into precise software engineering / technical documentation {target_lang}. Preserve code identifiers, CLI flags, API names, file paths, and Markdown formatting verbatim. Output only the translation."
            )),
            TranslateScene::ExplainCode => Some(format!(
                "Explain concisely in {target_lang} what the given code, command, regex, or technical snippet does, including its key logic and any notable caveats."
            )),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GlossaryEntry {
    pub source: String,
    #[serde(default)]
    pub target: String,
}

#[derive(Debug, Clone, Default)]
pub struct TranslateExtras {
    pub scene: TranslateScene,
    pub glossary: Vec<GlossaryEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PluginStateFile {
    default_target_lang: String,
    /// Ordered list of plugin IDs; first enabled plugin is the default priority engine.
    order: Vec<String>,
    enabled: HashMap<String, bool>,
    configs: HashMap<String, HashMap<String, String>>,
    #[serde(default)]
    glossary: Vec<GlossaryEntry>,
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
            glossary: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateRequest {
    pub text: String,
    pub source_lang: Option<String>,
    pub target_lang: Option<String>,
    pub provider_id: Option<String>,
    /// Whether runtime errors on a configured primary engine may automatically
    /// fall back to the next enabled & configured engine in priority order.
    /// Defaults to `true`; `test_provider` explicitly sets `false`.
    #[serde(default)]
    pub allow_fallback: Option<bool>,
    #[serde(default)]
    pub scene: TranslateScene,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MultiTranslateRequest {
    pub text: String,
    pub source_lang: Option<String>,
    pub target_lang: Option<String>,
    #[serde(default)]
    pub scene: TranslateScene,
    #[serde(default)]
    pub provider_ids: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MultiTranslateItem {
    pub provider_id: String,
    pub provider_name: String,
    pub translated_text: Option<String>,
    pub detected_source_lang: Option<String>,
    pub resolved_target_lang: String,
    pub duration_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MultiTranslateResponse {
    pub results: Vec<MultiTranslateItem>,
    pub detected_source_lang: Option<String>,
    pub resolved_target_lang: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateStreamSnapshot {
    pub job_id: u64,
    /// `"streaming"` | `"done"` | `"error"` | `"cancelled"`
    pub status: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detected_source_lang: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_target_lang: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dictionary: Option<DictionaryEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_id: Option<i64>,
    #[serde(default)]
    pub history_starred: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Default)]
struct StreamRuntimeState {
    next_job_id: u64,
    active_job_id: u64,
    snapshot: Option<TranslateStreamSnapshot>,
    abort_handle: Option<tokio::task::AbortHandle>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DictionaryPosGroup {
    pub pos: String,
    pub terms: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DictionaryEntry {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub phonetic: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_phonetic: Option<String>,
    #[serde(default)]
    pub groups: Vec<DictionaryPosGroup>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslateResponse {
    pub provider_id: String,
    pub translated_text: String,
    pub detected_source_lang: Option<String>,
    pub resolved_target_lang: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dictionary: Option<DictionaryEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_id: Option<i64>,
    #[serde(default)]
    pub history_starred: bool,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
    pub blocks: Vec<TranslatedBlock>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RetranslateBlocksOutput {
    pub blocks: Vec<TranslatedBlock>,
    pub provider_id: String,
    pub detected_source_lang: Option<String>,
    pub resolved_target_lang: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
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
    pub dictionary: Option<DictionaryEntry>,
}

pub struct BatchTranslateOutput {
    pub translations: Vec<String>,
    pub detected_source_lang: Option<String>,
    pub dictionary: Option<DictionaryEntry>,
}

struct RegistryData {
    state: PluginStateFile,
    custom_plugins: HashMap<String, CustomHttpPluginSpec>,
}

pub struct TranslateManager {
    data_dir: PathBuf,
    state_path: PathBuf,
    plugins_dir: PathBuf,
    registry: RwLock<RegistryData>,
    pending_payload: Mutex<Option<PendingTranslatePayload>>,
    latest_image_job: AtomicU64,
    stream_state: Mutex<StreamRuntimeState>,
    history: TranslateHistoryStore,
    client: OnceLock<Result<Client, String>>,
    stream_client: OnceLock<Result<Client, String>>,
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
        let history = TranslateHistoryStore::open(data_dir)?;

        let manager = Arc::new(Self {
            data_dir: data_dir.to_path_buf(),
            state_path,
            plugins_dir,
            registry: RwLock::new(RegistryData {
                state,
                custom_plugins,
            }),
            pending_payload: Mutex::new(None),
            latest_image_job: AtomicU64::new(0),
            stream_state: Mutex::new(StreamRuntimeState::default()),
            history,
            client: OnceLock::new(),
            stream_client: OnceLock::new(),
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

    pub fn is_plugin_debug_logging(&self) -> bool {
        http_adapter::is_debug_logging_enabled()
    }

    pub fn set_plugin_debug_logging(&self, enabled: bool) -> PluginDebugLogState {
        http_adapter::set_debug_logging_enabled(enabled)
    }

    pub fn plugin_debug_log_state(&self) -> PluginDebugLogState {
        http_adapter::debug_log_state()
    }

    pub fn clear_plugin_debug_logs(&self) -> PluginDebugLogState {
        http_adapter::clear_debug_logs()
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

    /// Re-reads `plugin_state.json` and `plugins/*.json` from disk (used after restoring a backup).
    pub fn reload_from_disk(&self) -> Result<Vec<TranslatorPluginView>, String> {
        let mut state = fs::read_to_string(&self.state_path)
            .ok()
            .and_then(|s| serde_json::from_str::<PluginStateFile>(&s).ok())
            .unwrap_or_default();
        let custom_plugins = load_custom_plugins_from_dir(&self.plugins_dir);
        sync_order_with_known(&mut state, &custom_plugins);
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            reg.state = state;
            reg.custom_plugins = custom_plugins;
        }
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
                    is_llm: false,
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
                let is_llm = http_adapter::is_llm_spec(spec);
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
                    is_llm,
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

    pub fn list_glossary(&self) -> Vec<GlossaryEntry> {
        self.registry
            .read()
            .map(|r| r.state.glossary.clone())
            .unwrap_or_default()
    }

    pub fn save_glossary(&self, entries: Vec<GlossaryEntry>) -> Result<Vec<GlossaryEntry>, String> {
        let mut cleaned: Vec<GlossaryEntry> = Vec::new();
        let mut seen: Vec<String> = Vec::new();
        for item in entries {
            let source = item.source.trim().to_string();
            if source.is_empty() {
                continue;
            }
            let target = item.target.trim().to_string();
            let dedup_key = if source.is_ascii() {
                source.to_ascii_lowercase()
            } else {
                source.clone()
            };
            if seen.contains(&dedup_key) {
                continue;
            }
            seen.push(dedup_key);
            cleaned.push(GlossaryEntry { source, target });
            if cleaned.len() >= 500 {
                break;
            }
        }
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            reg.state.glossary = cleaned.clone();
        }
        self.persist_current_state()?;
        Ok(cleaned)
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

        let primary_provider = self.resolve_provider_id(req.provider_id)?;
        let raw_target = req
            .target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.get_default_target_lang());
        let texts = vec![text.to_string()];
        let allow_fallback = req.allow_fallback.unwrap_or(true);
        let matched_glossary = matched_glossary_entries(text, &self.list_glossary());
        let extras = TranslateExtras {
            scene: req.scene,
            glossary: matched_glossary,
        };
        let (batch, resolved_target, actual_provider, fallback_from) = self
            .dispatch_with_fallback(
                &primary_provider,
                &texts,
                req.source_lang.as_deref(),
                &raw_target,
                text,
                allow_fallback,
                &extras,
            )
            .await?;

        let detected_source_lang = batch
            .detected_source_lang
            .or_else(|| detect_local_lang(text).map(str::to_string));
        let dictionary = batch.dictionary;
        let translated_text = batch.translations.into_iter().next().unwrap_or_default();
        // Persist text translations for the Settings → Translation History list.
        // Best-effort: a history write failure must never fail the translation itself.
        let (history_id, history_starred) = match self.history.record_now(
            text,
            &translated_text,
            detected_source_lang.as_deref(),
            &resolved_target,
            &actual_provider,
        ) {
            Ok((id, starred)) => (Some(id), starred),
            Err(_) => (None, false),
        };
        Ok(TranslateResponse {
            provider_id: actual_provider,
            translated_text,
            detected_source_lang,
            resolved_target_lang: resolved_target,
            fallback_from,
            dictionary,
            history_id,
            history_starred,
        })
    }

    /// Cancels any active streaming translation and frees buffered text immediately.
    pub fn cancel_stream(&self) {
        if let Ok(mut guard) = self.stream_state.lock() {
            if let Some(handle) = guard.abort_handle.take() {
                handle.abort();
            }
            guard.active_job_id = guard.active_job_id.wrapping_add(1);
            guard.snapshot = None;
        }
    }

    pub fn stream_state(&self, job_id: Option<u64>) -> Option<TranslateStreamSnapshot> {
        let guard = self.stream_state.lock().ok()?;
        let snap = guard.snapshot.as_ref()?;
        if let Some(wanted) = job_id {
            if snap.job_id != wanted {
                return None;
            }
        }
        Some(snap.clone())
    }

    /// Starts a non-blocking translation job on `runtime` that streams incremental tokens
    /// for SSE/NDJSON LLM plugins and resolves seamlessly for non-streaming engines as well.
    pub fn start_stream(
        self: &Arc<Self>,
        runtime: &tokio::runtime::Runtime,
        req: TranslateRequest,
        on_update: Arc<dyn Fn() + Send + Sync>,
        on_history: Arc<dyn Fn() + Send + Sync>,
        on_debug: Arc<dyn Fn() + Send + Sync>,
    ) -> Result<u64, String> {
        let trimmed = req.text.trim().to_string();
        if trimmed.is_empty() {
            return Err("请输入待翻译内容".to_string());
        }

        let job_id = {
            let mut guard = self
                .stream_state
                .lock()
                .map_err(|_| "Stream state lock poisoned")?;
            if let Some(handle) = guard.abort_handle.take() {
                handle.abort();
            }
            guard.next_job_id = guard.next_job_id.wrapping_add(1).max(1);
            let id = guard.next_job_id;
            guard.active_job_id = id;
            guard.snapshot = Some(TranslateStreamSnapshot {
                job_id: id,
                status: "streaming".to_string(),
                text: String::new(),
                provider_id: req.provider_id.clone(),
                detected_source_lang: None,
                resolved_target_lang: None,
                fallback_from: None,
                dictionary: None,
                history_id: None,
                history_starred: false,
                error: None,
            });
            id
        };

        let mgr = Arc::clone(self);
        let handle = runtime.spawn(async move {
            mgr.run_stream_job(job_id, req, on_update, on_history, on_debug)
                .await;
        });

        if let Ok(mut guard) = self.stream_state.lock() {
            if guard.active_job_id == job_id {
                guard.abort_handle = Some(handle.abort_handle());
            } else {
                handle.abort();
            }
        }

        Ok(job_id)
    }

    async fn run_stream_job(
        self: Arc<Self>,
        job_id: u64,
        req: TranslateRequest,
        on_update: Arc<dyn Fn() + Send + Sync>,
        on_history: Arc<dyn Fn() + Send + Sync>,
        on_debug: Arc<dyn Fn() + Send + Sync>,
    ) {
        let text = req.text.trim().to_string();
        let primary_provider = match self.resolve_provider_id(req.provider_id.clone()) {
            Ok(id) => id,
            Err(err) => {
                self.finish_stream_error(job_id, err, &on_update);
                return;
            }
        };

        let streaming_custom = {
            self.registry.read().ok().and_then(|reg| {
                let spec = reg.custom_plugins.get(&primary_provider)?.clone();
                if http_adapter::supports_streaming(&spec) {
                    let cfg = reg
                        .state
                        .configs
                        .get(&primary_provider)
                        .cloned()
                        .unwrap_or_default();
                    Some((spec, cfg))
                } else {
                    None
                }
            })
        };

        if let Some((spec, cfg_map)) = streaming_custom {
            let raw_target = req
                .target_lang
                .clone()
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| self.get_default_target_lang());
            let resolved_target = if req.scene == TranslateScene::ExplainCode {
                if raw_target.trim() == "auto" || raw_target.trim().is_empty() {
                    "zh-CN".to_string()
                } else {
                    raw_target.trim().to_string()
                }
            } else {
                resolve_target_lang(&raw_target, &text)
            };
            let detected_local = detect_local_lang(&text).map(str::to_string);
            let extras = TranslateExtras {
                scene: req.scene,
                glossary: matched_glossary_entries(&text, &self.list_glossary()),
            };

            let client = match self.stream_http_client() {
                Ok(c) => c,
                Err(err) => {
                    self.finish_stream_error(job_id, err, &on_update);
                    return;
                }
            };

            let mut last_emit = Instant::now() - Duration::from_secs(1);
            let mut emitted_any = false;
            let mgr_ref = &self;
            let on_update_ref = &on_update;

            let stream_res = http_adapter::translate_one_stream(
                client,
                &spec,
                &cfg_map,
                &text,
                req.source_lang.as_deref(),
                &resolved_target,
                &extras,
                |delta| {
                    if delta.is_empty() {
                        return;
                    }
                    let should_notify = {
                        let Ok(mut guard) = mgr_ref.stream_state.lock() else {
                            return;
                        };
                        if guard.active_job_id != job_id {
                            return;
                        }
                        if let Some(snap) = guard.snapshot.as_mut() {
                            snap.text.push_str(delta);
                            snap.provider_id = Some(primary_provider.clone());
                            snap.detected_source_lang = detected_local.clone();
                            snap.resolved_target_lang = Some(resolved_target.clone());
                        }
                        let first = !emitted_any;
                        emitted_any = true;
                        first || last_emit.elapsed() >= Duration::from_millis(35)
                    };
                    if should_notify {
                        last_emit = Instant::now();
                        on_update_ref();
                    }
                },
            )
            .await;

            if self.is_plugin_debug_logging() {
                on_debug();
            }

            match stream_res {
                Ok(out) => {
                    let detected = out.detected_source_lang.or(detected_local);
                    let (history_id, history_starred) = match self.history.record_now(
                        &text,
                        &out.translated_text,
                        detected.as_deref(),
                        &resolved_target,
                        &primary_provider,
                    ) {
                        Ok((id, starred)) => (Some(id), starred),
                        Err(_) => (None, false),
                    };
                    let committed = self.update_stream_snapshot(job_id, |snap| {
                        snap.status = "done".to_string();
                        snap.text = out.translated_text;
                        snap.provider_id = Some(primary_provider);
                        snap.detected_source_lang = detected;
                        snap.resolved_target_lang = Some(resolved_target);
                        snap.history_id = history_id;
                        snap.history_starred = history_starred;
                        snap.error = None;
                    });
                    if committed {
                        on_history();
                        on_update();
                    }
                    return;
                }
                Err(err) => {
                    // First: if the streaming request failed BEFORE emitting any token (e.g.
                    // an LLM gateway rejected `stream: true` or used a custom response schema),
                    // transparently retry the SAME AI plugin via non-streaming HTTP so any
                    // plugin that passes Settings → Test also works reliably in the popup.
                    let mut final_err = err;
                    if !emitted_any {
                        if let Ok(non_stream_client) = self.http_client() {
                            let retry = http_adapter::translate_one_with_extras(
                                non_stream_client,
                                &spec,
                                &cfg_map,
                                &text,
                                req.source_lang.as_deref(),
                                &resolved_target,
                                &extras,
                            )
                            .await;
                            if self.is_plugin_debug_logging() {
                                on_debug();
                            }
                            match retry {
                                Ok(out) => {
                                    let detected = out.detected_source_lang.or(detected_local);
                                    let (history_id, history_starred) = match self.history.record_now(
                                        &text,
                                        &out.translated_text,
                                        detected.as_deref(),
                                        &resolved_target,
                                        &primary_provider,
                                    ) {
                                        Ok((id, starred)) => (Some(id), starred),
                                        Err(_) => (None, false),
                                    };
                                    let committed = self.update_stream_snapshot(job_id, |snap| {
                                        snap.status = "done".to_string();
                                        snap.text = out.translated_text;
                                        snap.provider_id = Some(primary_provider);
                                        snap.detected_source_lang = detected;
                                        snap.resolved_target_lang = Some(resolved_target);
                                        snap.history_id = history_id;
                                        snap.history_starred = history_starred;
                                        snap.error = None;
                                    });
                                    if committed {
                                        on_history();
                                        on_update();
                                    }
                                    return;
                                }
                                Err(retry_err) => {
                                    final_err = retry_err;
                                }
                            }
                        }
                    }

                    // If still failed before producing any token and fallback is allowed,
                    // seamlessly fall back to remaining configured engines.
                    let allow_fallback = req.allow_fallback.unwrap_or(true);
                    if !emitted_any && allow_fallback {
                        let candidates = self.fallback_candidates(&primary_provider);
                        if !candidates.is_empty() {
                            let texts = vec![text.clone()];
                            let mut tried = Vec::with_capacity(candidates.len());
                            for candidate_id in candidates {
                                match self
                                    .dispatch_with_auto_flip(
                                        &candidate_id,
                                        &texts,
                                        req.source_lang.as_deref(),
                                        &raw_target,
                                        &text,
                                        &extras,
                                    )
                                    .await
                                {
                                    Ok((batch, fb_target)) => {
                                        let detected = batch
                                            .detected_source_lang
                                            .or_else(|| detect_local_lang(&text).map(str::to_string));
                                        let translated_text =
                                            batch.translations.into_iter().next().unwrap_or_default();
                                        let (history_id, history_starred) = match self.history.record_now(
                                            &text,
                                            &translated_text,
                                            detected.as_deref(),
                                            &fb_target,
                                            &candidate_id,
                                        ) {
                                            Ok((id, starred)) => (Some(id), starred),
                                            Err(_) => (None, false),
                                        };
                                        let committed = self.update_stream_snapshot(job_id, |snap| {
                                            snap.status = "done".to_string();
                                            snap.text = translated_text;
                                            snap.provider_id = Some(candidate_id);
                                            snap.fallback_from = Some(primary_provider.clone());
                                            snap.detected_source_lang = detected;
                                            snap.resolved_target_lang = Some(fb_target);
                                            snap.dictionary = batch.dictionary;
                                            snap.history_id = history_id;
                                            snap.history_starred = history_starred;
                                            snap.error = None;
                                        });
                                        if committed {
                                            on_history();
                                            on_update();
                                        }
                                        return;
                                    }
                                    Err(_) => tried.push(candidate_id),
                                }
                            }
                            let combined = format!(
                                "{final_err}（已尝试备用引擎 {} 均失败）",
                                tried.join("、")
                            );
                            self.finish_stream_error(job_id, combined, &on_update);
                            return;
                        }
                    }
                    self.finish_stream_error(job_id, final_err, &on_update);
                    return;
                }
            }
        }

        // Non-streaming engine (Google Free, Volcengine, DeepLX, etc.): run standard translate path.
        let res = self.translate(req).await;
        if self.is_plugin_debug_logging() {
            on_debug();
        }
        match res {
            Ok(resp) => {
                let committed = self.update_stream_snapshot(job_id, |snap| {
                    snap.status = "done".to_string();
                    snap.text = resp.translated_text;
                    snap.provider_id = Some(resp.provider_id);
                    snap.detected_source_lang = resp.detected_source_lang;
                    snap.resolved_target_lang = Some(resp.resolved_target_lang);
                    snap.fallback_from = resp.fallback_from;
                    snap.dictionary = resp.dictionary;
                    snap.history_id = resp.history_id;
                    snap.history_starred = resp.history_starred;
                    snap.error = None;
                });
                if committed {
                    on_history();
                    on_update();
                }
            }
            Err(err) => {
                self.finish_stream_error(job_id, err, &on_update);
            }
        }
    }

    fn update_stream_snapshot(
        &self,
        job_id: u64,
        mutate: impl FnOnce(&mut TranslateStreamSnapshot),
    ) -> bool {
        let Ok(mut guard) = self.stream_state.lock() else {
            return false;
        };
        if guard.active_job_id != job_id {
            return false;
        }
        if let Some(snap) = guard.snapshot.as_mut() {
            mutate(snap);
            guard.abort_handle = None;
            return true;
        }
        false
    }

    fn finish_stream_error(
        &self,
        job_id: u64,
        err: String,
        on_update: &Arc<dyn Fn() + Send + Sync>,
    ) {
        let committed = self.update_stream_snapshot(job_id, |snap| {
            snap.status = "error".to_string();
            snap.error = Some(err);
        });
        if committed {
            on_update();
        }
    }

    /// Translates `req.text` concurrently across up to 3 enabled & configured engines
    /// in priority order for side-by-side comparison.
    pub async fn translate_multi(
        self: &Arc<Self>,
        req: MultiTranslateRequest,
    ) -> Result<MultiTranslateResponse, String> {
        let text = req.text.trim().to_string();
        if text.is_empty() {
            return Err("请输入待翻译内容".to_string());
        }

        let plugins = self.list_plugins();
        let chosen: Vec<(String, String)> = if let Some(ids) = req.provider_ids.filter(|v| !v.is_empty()) {
            ids.into_iter()
                .filter_map(|id| {
                    plugins
                        .iter()
                        .find(|p| p.id == id)
                        .map(|p| (p.id.clone(), p.name.clone()))
                })
                .take(3)
                .collect()
        } else {
            plugins
                .iter()
                .filter(|p| p.enabled && p.configured)
                .take(3)
                .map(|p| (p.id.clone(), p.name.clone()))
                .collect()
        };

        if chosen.is_empty() {
            return Err("当前没有可用的已配置翻译引擎，请前往「设置 → 翻译插件」启用并配置".to_string());
        }

        let raw_target = req
            .target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.get_default_target_lang());
        let fallback_resolved_target = resolve_target_lang(&raw_target, &text);
        let matched_glossary = matched_glossary_entries(&text, &self.list_glossary());
        let extras = Arc::new(TranslateExtras {
            scene: req.scene,
            glossary: matched_glossary,
        });
        let source_lang = req.source_lang.clone();

        let mut join_set = tokio::task::JoinSet::new();
        for (idx, (provider_id, provider_name)) in chosen.into_iter().enumerate() {
            let mgr = Arc::clone(self);
            let text_clone = text.clone();
            let raw_target_clone = raw_target.clone();
            let fallback_tgt = fallback_resolved_target.clone();
            let src_clone = source_lang.clone();
            let extras_clone = Arc::clone(&extras);

            join_set.spawn(async move {
                let started = Instant::now();
                let texts = vec![text_clone.clone()];
                let res = mgr
                    .dispatch_with_auto_flip(
                        &provider_id,
                        &texts,
                        src_clone.as_deref(),
                        &raw_target_clone,
                        &text_clone,
                        &extras_clone,
                    )
                    .await;
                let duration_ms = started.elapsed().as_millis() as u64;
                let item = match res {
                    Ok((batch, resolved_target)) => MultiTranslateItem {
                        provider_id,
                        provider_name,
                        translated_text: batch.translations.into_iter().next(),
                        detected_source_lang: batch
                            .detected_source_lang
                            .or_else(|| detect_local_lang(&text_clone).map(str::to_string)),
                        resolved_target_lang: resolved_target,
                        duration_ms,
                        error: None,
                    },
                    Err(err) => MultiTranslateItem {
                        provider_id,
                        provider_name,
                        translated_text: None,
                        detected_source_lang: None,
                        resolved_target_lang: fallback_tgt,
                        duration_ms,
                        error: Some(err),
                    },
                };
                (idx, item)
            });
        }

        let mut indexed: Vec<(usize, MultiTranslateItem)> = Vec::new();
        while let Some(joined) = join_set.join_next().await {
            if let Ok(pair) = joined {
                indexed.push(pair);
            }
        }
        indexed.sort_by_key(|(idx, _)| *idx);
        let results: Vec<MultiTranslateItem> = indexed.into_iter().map(|(_, item)| item).collect();

        let detected_source_lang = results
            .iter()
            .find_map(|r| r.detected_source_lang.clone())
            .or_else(|| detect_local_lang(&text).map(str::to_string));
        let resolved_target_lang = results
            .iter()
            .find(|r| r.translated_text.is_some())
            .map(|r| r.resolved_target_lang.clone())
            .unwrap_or(fallback_resolved_target);

        // Best-effort history recording for the top successful engine.
        if let Some(first_ok) = results.iter().find(|r| r.translated_text.is_some()) {
            if let Some(trans) = first_ok.translated_text.as_deref() {
                let _ = self.history.record_now(
                    &text,
                    trans,
                    detected_source_lang.as_deref(),
                    &first_ok.resolved_target_lang,
                    &first_ok.provider_id,
                );
            }
        }

        Ok(MultiTranslateResponse {
            results,
            detected_source_lang,
            resolved_target_lang,
        })
    }

    pub fn history_list(
        &self,
        query: Option<&str>,
        limit: Option<u32>,
        starred_only: bool,
    ) -> Result<Vec<TranslateHistoryItem>, String> {
        self.history.list(query, limit, starred_only)
    }

    pub fn history_toggle_star(&self, id: i64) -> Result<bool, String> {
        self.history.toggle_star(id)
    }

    pub fn history_delete(&self, id: i64) -> Result<(), String> {
        self.history.delete(id)
    }

    pub fn history_clear(&self, keep_starred: bool) -> Result<(), String> {
        self.history.clear(keep_starred)
    }

    pub fn history_export(&self, format: &str, starred_only: bool) -> Result<String, String> {
        self.history.export(format, starred_only)
    }

    pub async fn translate_image(
        &self,
        img: RgbaImage,
        png_bytes: Vec<u8>,
        image_data_url: String,
        provider_id: Option<String>,
        target_lang: Option<String>,
    ) -> Result<ImageTranslateResult, String> {
        self.translate_image_with_packs(
            img,
            png_bytes,
            image_data_url,
            provider_id,
            target_lang,
            None,
        )
        .await
    }

    pub async fn translate_image_with_packs(
        &self,
        img: RgbaImage,
        png_bytes: Vec<u8>,
        image_data_url: String,
        provider_id: Option<String>,
        target_lang: Option<String>,
        bundled_packs_dir: Option<PathBuf>,
    ) -> Result<ImageTranslateResult, String> {
        let img_width = img.width();
        let img_height = img.height();
        let data_dir = self.data_dir.clone();

        let ocr_blocks = tokio::task::spawn_blocking(move || {
            ocr::recognize_image_with_pack(&img, &png_bytes, &data_dir, bundled_packs_dir.as_deref())
        })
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
                fallback_from: None,
                blocks: Vec::new(),
            });
        }

        let joined_sample: String = ocr_blocks
            .iter()
            .map(|b| b.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let texts: Vec<String> = ocr_blocks.iter().map(|b| b.text.clone()).collect();
        let extras = TranslateExtras {
            scene: TranslateScene::Standard,
            glossary: matched_glossary_entries(&joined_sample, &self.list_glossary()),
        };
        let (batch, resolved_target, actual_provider, fallback_from) = self
            .dispatch_with_fallback(
                &resolved_provider,
                &texts,
                None,
                &raw_target,
                &joined_sample,
                true,
                &extras,
            )
            .await?;

        let detected_source_lang = batch
            .detected_source_lang
            .or_else(|| detect_local_lang(&joined_sample).map(str::to_string));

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
            provider_id: actual_provider,
            detected_source_lang,
            resolved_target_lang: resolved_target,
            fallback_from,
            blocks,
        })
    }

    pub async fn retranslate_blocks(
        &self,
        blocks: Vec<TranslatedBlock>,
        provider_id: Option<String>,
        target_lang: Option<String>,
    ) -> Result<RetranslateBlocksOutput, String> {
        let resolved_provider = self.resolve_provider_id(provider_id)?;
        let raw_target = target_lang
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.get_default_target_lang());

        if blocks.is_empty() {
            return Ok(RetranslateBlocksOutput {
                blocks,
                provider_id: resolved_provider,
                detected_source_lang: None,
                resolved_target_lang: raw_target,
                fallback_from: None,
            });
        }

        let joined_sample: String = blocks
            .iter()
            .map(|b| b.original.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let texts: Vec<String> = blocks.iter().map(|b| b.original.clone()).collect();
        let extras = TranslateExtras {
            scene: TranslateScene::Standard,
            glossary: matched_glossary_entries(&joined_sample, &self.list_glossary()),
        };

        let (batch, resolved_target, actual_provider, fallback_from) = self
            .dispatch_with_fallback(
                &resolved_provider,
                &texts,
                None,
                &raw_target,
                &joined_sample,
                true,
                &extras,
            )
            .await?;

        let detected_source_lang = batch
            .detected_source_lang
            .or_else(|| detect_local_lang(&joined_sample).map(str::to_string));

        let updated = blocks
            .into_iter()
            .zip(batch.translations)
            .map(|(mut b, translated)| {
                b.translated = translated;
                b
            })
            .collect();

        Ok(RetranslateBlocksOutput {
            blocks: updated,
            provider_id: actual_provider,
            detected_source_lang,
            resolved_target_lang: resolved_target,
            fallback_from,
        })
    }

    pub async fn test_provider(&self, provider_id: &str) -> Result<TranslateResponse, String> {
        self.translate(TranslateRequest {
            text: "Hello, PinClip!".to_string(),
            source_lang: Some("en".to_string()),
            target_lang: Some("zh-CN".to_string()),
            provider_id: Some(provider_id.to_string()),
            allow_fallback: Some(false),
            scene: TranslateScene::Standard,
        })
        .await
    }

    /// Returns ordered enabled & configured fallback plugin IDs when the primary plugin
    /// is itself configured (so missing credentials on a primary engine still surface clearly).
    fn fallback_candidates(&self, primary_id: &str) -> Vec<String> {
        let plugins = self.list_plugins();
        let primary_configured = plugins
            .iter()
            .find(|p| p.id == primary_id)
            .map(|p| p.configured)
            .unwrap_or(false);
        if !primary_configured {
            return Vec::new();
        }
        plugins
            .into_iter()
            .filter(|p| p.id != primary_id && p.enabled && p.configured)
            .map(|p| p.id)
            .collect()
    }

    #[allow(clippy::too_many_arguments)]
    async fn dispatch_with_fallback(
        &self,
        primary_id: &str,
        texts: &[String],
        source_lang: Option<&str>,
        raw_target: &str,
        sample_text: &str,
        allow_fallback: bool,
        extras: &TranslateExtras,
    ) -> Result<(BatchTranslateOutput, String, String, Option<String>), String> {
        match self
            .dispatch_with_auto_flip(primary_id, texts, source_lang, raw_target, sample_text, extras)
            .await
        {
            Ok((batch, resolved_target)) => {
                Ok((batch, resolved_target, primary_id.to_string(), None))
            }
            Err(primary_err) => {
                if !allow_fallback {
                    return Err(primary_err);
                }
                let candidates = self.fallback_candidates(primary_id);
                if candidates.is_empty() {
                    return Err(primary_err);
                }
                let mut tried = Vec::with_capacity(candidates.len());
                for candidate_id in candidates {
                    match self
                        .dispatch_with_auto_flip(
                            &candidate_id,
                            texts,
                            source_lang,
                            raw_target,
                            sample_text,
                            extras,
                        )
                        .await
                    {
                        Ok((batch, resolved_target)) => {
                            return Ok((
                                batch,
                                resolved_target,
                                candidate_id,
                                Some(primary_id.to_string()),
                            ));
                        }
                        Err(_) => {
                            tried.push(candidate_id);
                        }
                    }
                }
                Err(format!(
                    "{primary_err}（已尝试备用引擎 {} 均失败）",
                    tried.join("、")
                ))
            }
        }
    }

    async fn dispatch_with_auto_flip(
        &self,
        provider_id: &str,
        texts: &[String],
        source_lang: Option<&str>,
        raw_target: &str,
        sample_text: &str,
        extras: &TranslateExtras,
    ) -> Result<(BatchTranslateOutput, String), String> {
        let mut resolved_target = if extras.scene == TranslateScene::ExplainCode {
            // In Explain Code mode, default auto target to Chinese when the input is ASCII code.
            if raw_target.trim() == "auto" || raw_target.trim().is_empty() {
                "zh-CN".to_string()
            } else {
                raw_target.trim().to_string()
            }
        } else {
            resolve_target_lang(raw_target, sample_text)
        };
        let effective_source = match source_lang {
            Some(s) if !s.trim().is_empty() => Some(s),
            _ => Some("auto"),
        };

        let mut batch = self
            .dispatch_batch(provider_id, texts, effective_source, &resolved_target, extras)
            .await?;

        // Do not auto-flip in Polish or Explain Code modes (same-language polish is intentional!).
        if matches!(extras.scene, TranslateScene::Polish | TranslateScene::ExplainCode) {
            return Ok((batch, resolved_target));
        }

        // If the engine's detected source language (or unchanged output fallback) matches the
        // resolved target (e.g. user selected English while translating English text), auto-flip
        // the target language and re-translate once so we never return the input as-is.
        let same_by_detector = batch
            .detected_source_lang
            .as_deref()
            .map(|det| same_language(det, &resolved_target))
            .unwrap_or(false);
        let same_by_echo = batch.detected_source_lang.is_none()
            && !texts.is_empty()
            && texts_effectively_unchanged(texts, &batch.translations);

        if same_by_detector || same_by_echo {
            let flipped = flip_same_language_target(&resolved_target);
            if !same_language(&flipped, &resolved_target) {
                let first_detected = batch.detected_source_lang.clone();
                let mut retried = self
                    .dispatch_batch(provider_id, texts, effective_source, &flipped, extras)
                    .await?;
                if retried.detected_source_lang.is_none() {
                    retried.detected_source_lang = first_detected;
                }
                batch = retried;
                resolved_target = flipped;
            }
        }

        Ok((batch, resolved_target))
    }

    async fn dispatch_batch(
        &self,
        provider_id: &str,
        texts: &[String],
        source_lang: Option<&str>,
        target_lang: &str,
        extras: &TranslateExtras,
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

        let client = self.http_client()?;

        let use_placeholder_glossary = !extras.glossary.is_empty()
            && match provider_id {
                "google-free" | "volcengine" => true,
                _ => custom_spec
                    .as_ref()
                    .map(|s| !http_adapter::is_llm_spec(s) && !http_adapter::uses_glossary_token(s))
                    .unwrap_or(false),
            };

        let (effective_texts, placeholder_maps): (Vec<String>, Vec<Vec<(String, String)>>) =
            if use_placeholder_glossary {
                texts
                    .iter()
                    .map(|t| protect_glossary_terms(t, &extras.glossary))
                    .unzip()
            } else {
                (texts.to_vec(), Vec::new())
            };

        let mut out = match provider_id {
            "google-free" => {
                google::translate_batch(client, &effective_texts, source_lang, target_lang).await?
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
                    client,
                    &volc_cfg,
                    &effective_texts,
                    source_lang,
                    target_lang,
                )
                .await?
            }
            _ => {
                let spec = custom_spec
                    .ok_or_else(|| format!("未找到翻译插件: {provider_id}"))?;
                http_adapter::translate_batch_with_extras(
                    client,
                    &spec,
                    &cfg_map,
                    &effective_texts,
                    source_lang,
                    target_lang,
                    extras,
                )
                .await?
            }
        };

        if use_placeholder_glossary {
            for (translated, map) in out.translations.iter_mut().zip(placeholder_maps.iter()) {
                if !map.is_empty() {
                    *translated = restore_glossary_terms(translated, map);
                }
            }
        }

        Ok(out)
    }

    /// Lazily initializes the HTTP/TLS client on first translation call so cold startup
    /// skips root CA loading and connection pool allocation until actually needed.
    fn http_client(&self) -> Result<&Client, String> {
        self.client
            .get_or_init(|| {
                Client::builder()
                    .connect_timeout(Duration::from_secs(15))
                    .timeout(Duration::from_secs(60))
                    .user_agent("PinClip/0.1")
                    .pool_idle_timeout(Duration::from_secs(30))
                    .pool_max_idle_per_host(2)
                    .build()
                    .map_err(|e| format!("Failed to create HTTP client: {e}"))
            })
            .as_ref()
            .map_err(Clone::clone)
    }

    /// Dedicated HTTP client for SSE/NDJSON streaming with no total-body timeout
    /// (individual header and chunk idle timeouts are enforced in `translate_one_stream`),
    /// preventing reasoning/thinking LLMs from being cut off mid-stream.
    fn stream_http_client(&self) -> Result<&Client, String> {
        self.stream_client
            .get_or_init(|| {
                Client::builder()
                    .connect_timeout(Duration::from_secs(15))
                    .user_agent("PinClip/0.1")
                    .pool_idle_timeout(Duration::from_secs(30))
                    .pool_max_idle_per_host(2)
                    .build()
                    .map_err(|e| format!("Failed to create streaming HTTP client: {e}"))
            })
            .as_ref()
            .map_err(Clone::clone)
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
                    field_type: PluginFieldType::Secret,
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

/// Picks the most representative `detected_source_lang` across batch items weighted by text length.
pub(crate) fn pick_weighted_detected_lang(
    items: impl IntoIterator<Item = (usize, Option<String>)>,
) -> Option<String> {
    let mut scores: HashMap<String, usize> = HashMap::new();
    for (weight, lang_opt) in items {
        let Some(raw) = lang_opt else { continue };
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
            continue;
        }
        let normalized = normalize_lang_code(trimmed);
        *scores.entry(normalized).or_insert(0) += weight.max(1);
    }
    scores
        .into_iter()
        .max_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)))
        .map(|(lang, _)| lang)
}

/// Normalizes language codes from different engines (Google `zh-CN`, Volcengine `zh`, etc.).
pub fn normalize_lang_code(code: &str) -> String {
    let lower = code.trim().to_ascii_lowercase();
    match lower.as_str() {
        "zh" | "zh-cn" | "zh-hans" | "zh_cn" | "chs" => "zh-CN".to_string(),
        "zh-tw" | "zh-hk" | "zh-hant" | "zh_tw" | "cht" => "zh-TW".to_string(),
        "jp" | "ja" | "ja-jp" => "ja".to_string(),
        "kr" | "kor" | "ko" | "ko-kr" => "ko".to_string(),
        "fra" | "fr" | "fr-fr" => "fr".to_string(),
        "spa" | "es" | "es-es" => "es".to_string(),
        "vie" | "vi" => "vi".to_string(),
        "ara" | "ar" => "ar".to_string(),
        _ if lower.starts_with("en-") || lower == "en" => "en".to_string(),
        _ => code.trim().to_string(),
    }
}

/// Returns true if two language codes refer to the same language family (e.g. `zh` and `zh-CN`).
pub fn same_language(a: &str, b: &str) -> bool {
    let na = normalize_lang_code(a).to_ascii_lowercase();
    let nb = normalize_lang_code(b).to_ascii_lowercase();
    if na == nb {
        return true;
    }
    matches!(
        (na.as_str(), nb.as_str()),
        ("zh-cn", "zh-tw") | ("zh-tw", "zh-cn")
    )
}

fn flip_same_language_target(target: &str) -> String {
    match normalize_lang_code(target).as_str() {
        "en" => "zh-CN".to_string(),
        "zh-CN" | "zh-TW" => "en".to_string(),
        _ => "zh-CN".to_string(),
    }
}

fn texts_effectively_unchanged(originals: &[String], translations: &[String]) -> bool {
    if originals.len() != translations.len() || originals.is_empty() {
        return false;
    }
    let mut comparable = 0usize;
    let mut identical = 0usize;
    for (orig, trans) in originals.iter().zip(translations.iter()) {
        let o = orig.trim();
        let t = trans.trim();
        // Skip very short codes/numbers that naturally remain identical across languages
        if o.chars().filter(|c| c.is_alphabetic()).count() < 2 {
            continue;
        }
        comparable += 1;
        if o.eq_ignore_ascii_case(t) {
            identical += 1;
        }
    }
    comparable > 0 && identical == comparable
}

/// Fast local script-based language detection (`zh-CN`, `ja`, `ko`, `ru`, etc.).
/// Uses token-weighted Han vs Latin comparison so Chinese sentences containing long English
/// identifiers are still detected as Chinese, while English pages with minor CJK tags are not.
pub fn detect_local_lang(sample_text: &str) -> Option<&'static str> {
    let mut han = 0usize;
    let mut kana = 0usize;
    let mut hangul = 0usize;
    let mut cyrillic = 0usize;
    let mut latin_letters = 0usize;
    let mut total_letters = 0usize;

    for ch in sample_text.chars() {
        if ch.is_whitespace() || ch.is_ascii_punctuation() {
            continue;
        }
        if ('\u{3040}'..='\u{309F}').contains(&ch)
            || ('\u{30A0}'..='\u{30FF}').contains(&ch)
            || ('\u{31F0}'..='\u{31FF}').contains(&ch)
        {
            kana += 1;
            total_letters += 1;
        } else if ('\u{AC00}'..='\u{D7AF}').contains(&ch)
            || ('\u{1100}'..='\u{11FF}').contains(&ch)
            || ('\u{3130}'..='\u{318F}').contains(&ch)
        {
            hangul += 1;
            total_letters += 1;
        } else if ('\u{4E00}'..='\u{9FFF}').contains(&ch)
            || ('\u{3400}'..='\u{4DBF}').contains(&ch)
        {
            han += 1;
            total_letters += 1;
        } else if ('\u{0400}'..='\u{04FF}').contains(&ch) {
            cyrillic += 1;
            total_letters += 1;
        } else if ch.is_alphabetic() {
            latin_letters += 1;
            total_letters += 1;
        }
    }

    if total_letters == 0 {
        return None;
    }
    if kana >= 2 || (kana > 0 && kana >= hangul) {
        return Some("ja");
    }
    if hangul >= 2 || (hangul > 0 && hangul >= han) {
        return Some("ko");
    }
    if cyrillic >= 2 && cyrillic > latin_letters && cyrillic > han {
        return Some("ru");
    }
    if han > 0 {
        let latin_tokens = sample_text
            .split(|c: char| !c.is_alphanumeric() && c != '_' && c != '-')
            .filter(|tok| tok.chars().any(|c| c.is_ascii_alphabetic()))
            .count();
        if latin_tokens == 0 || han >= latin_tokens || han * 5 >= total_letters {
            return Some("zh-CN");
        }
    }
    None
}

/// Resolves target language:
/// - `"auto"`: Chinese -> `"en"`, everything else (English/Japanese/Korean/etc.) -> `"zh-CN"`
/// - Explicit target (e.g. `"en"`, `"zh-CN"`, `"ja"`, `"ko"`): immediately flips if it clearly
///   matches the detected local script of `sample_text` so X -> X is prevented before dispatch.
pub fn resolve_target_lang(requested: &str, sample_text: &str) -> String {
    let trimmed = requested.trim();
    let local = detect_local_lang(sample_text);

    if trimmed != "auto" && !trimmed.is_empty() {
        if let Some(detected) = local {
            if same_language(detected, trimmed) {
                return flip_same_language_target(trimmed);
            }
        }
        return trimmed.to_string();
    }

    if local == Some("zh-CN") {
        "en".to_string()
    } else {
        "zh-CN".to_string()
    }
}

/// Returns glossary entries whose `source` actually appears in `text` (longest first).
pub fn matched_glossary_entries(text: &str, entries: &[GlossaryEntry]) -> Vec<GlossaryEntry> {
    if text.is_empty() || entries.is_empty() {
        return Vec::new();
    }
    let mut sorted: Vec<GlossaryEntry> = entries
        .iter()
        .filter(|e| !e.source.trim().is_empty())
        .cloned()
        .collect();
    sorted.sort_by_key(|e| std::cmp::Reverse(e.source.chars().count()));
    sorted
        .into_iter()
        .filter(|entry| find_glossary_match(text, &entry.source).is_some())
        .collect()
}

fn find_glossary_match(haystack: &str, needle: &str) -> Option<(usize, usize)> {
    if needle.is_empty() {
        return None;
    }
    let ascii_word = needle
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == ' ');
    if ascii_word {
        let lower_hay = haystack.to_ascii_lowercase();
        let lower_needle = needle.to_ascii_lowercase();
        let mut search_from = 0usize;
        while let Some(rel) = lower_hay[search_from..].find(&lower_needle) {
            let start = search_from + rel;
            let end = start + lower_needle.len();
            let left_ok = haystack[..start]
                .chars()
                .next_back()
                .map(|c| !c.is_ascii_alphanumeric())
                .unwrap_or(true);
            let right_ok = haystack[end..]
                .chars()
                .next()
                .map(|c| !c.is_ascii_alphanumeric())
                .unwrap_or(true);
            if left_ok && right_ok {
                return Some((start, end));
            }
            search_from = start + 1;
            while search_from < lower_hay.len() && !lower_hay.is_char_boundary(search_from) {
                search_from += 1;
            }
        }
        None
    } else {
        haystack.find(needle).map(|start| (start, start + needle.len()))
    }
}

/// Replaces matched glossary terms with machine-translation-safe tokens (`PCG9001`, etc.)
/// so traditional MT engines preserve product names or fixed translations verbatim.
pub fn protect_glossary_terms(
    text: &str,
    entries: &[GlossaryEntry],
) -> (String, Vec<(String, String)>) {
    let mut result = text.to_string();
    let mut mappings: Vec<(String, String)> = Vec::new();
    let mut counter = 1usize;

    for entry in entries {
        let replacement = if entry.target.trim().is_empty() {
            entry.source.clone()
        } else {
            entry.target.trim().to_string()
        };
        let mut token = format!("PCG{:04}", 9000 + counter);
        let lower_result = result.to_ascii_lowercase();
        while lower_result.contains(&token.to_ascii_lowercase()) {
            counter += 1;
            token = format!("PCG{:04}", 9000 + counter);
        }

        let mut replaced_any = false;
        let mut rebuilt = String::with_capacity(result.len());
        let mut cursor = 0usize;
        while cursor < result.len() {
            if let Some((rel_start, rel_end)) = find_glossary_match(&result[cursor..], &entry.source) {
                rebuilt.push_str(&result[cursor..cursor + rel_start]);
                rebuilt.push_str(&token);
                cursor += rel_end;
                replaced_any = true;
            } else {
                rebuilt.push_str(&result[cursor..]);
                break;
            }
        }
        if replaced_any {
            result = rebuilt;
            mappings.push((token, replacement));
            counter += 1;
        }
    }

    (result, mappings)
}

/// Restores glossary placeholder tokens (case-insensitively) back to their target terms.
pub fn restore_glossary_terms(text: &str, mappings: &[(String, String)]) -> String {
    let mut out = text.to_string();
    for (token, replacement) in mappings {
        let lower_token = token.to_ascii_lowercase();
        let mut rebuilt = String::with_capacity(out.len());
        let mut cursor = 0usize;
        let lower_out = out.to_ascii_lowercase();
        while cursor < out.len() {
            if let Some(rel) = lower_out[cursor..].find(&lower_token) {
                let start = cursor + rel;
                let end = start + token.len();
                rebuilt.push_str(&out[cursor..start]);
                rebuilt.push_str(replacement);
                cursor = end;
            } else {
                rebuilt.push_str(&out[cursor..]);
                break;
            }
        }
        out = rebuilt;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_resolves_zh_en_and_mixed_text() {
        assert_eq!(resolve_target_lang("auto", "Hello world"), "zh-CN");
        assert_eq!(resolve_target_lang("auto", "你好世界 PinClip"), "en");
        assert_eq!(
            resolve_target_lang("auto", "在 ScreenshotOverlayController 中处理拖拽"),
            "en"
        );
        assert_eq!(
            resolve_target_lang("auto", "Click OK to confirm and continue reading the documentation 点击"),
            "zh-CN"
        );
        assert_eq!(resolve_target_lang("auto", "こんにちは世界"), "zh-CN");
        assert_eq!(resolve_target_lang("auto", "안녕하세요"), "zh-CN");
        assert_eq!(resolve_target_lang("ja", "Hello"), "ja");
    }

    #[test]
    fn flips_when_explicit_target_matches_script() {
        assert_eq!(resolve_target_lang("zh-CN", "你好世界"), "en");
        assert_eq!(resolve_target_lang("ja", "こんにちは"), "zh-CN");
        assert_eq!(resolve_target_lang("ko", "안녕하세요"), "zh-CN");
        assert!(same_language("zh", "zh-CN"));
        assert!(same_language("en-US", "en"));
        assert_eq!(flip_same_language_target("en"), "zh-CN");
    }

    #[test]
    fn picks_majority_detected_language_by_weight() {
        let items = vec![
            (2, Some("zh-CN".to_string())),
            (40, Some("en".to_string())),
            (25, Some("en".to_string())),
        ];
        assert_eq!(pick_weighted_detected_lang(items).as_deref(), Some("en"));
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

    #[test]
    fn fallback_candidates_respect_configuration_and_priority() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_fallback_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mgr = TranslateManager::new(&dir).unwrap();

        let broken_spec = r#"{
            "schema_version": 1,
            "id": "broken-primary",
            "name": "Broken Primary",
            "description": "Primary that fails at runtime",
            "config_schema": [
                { "key": "endpoint", "label": "Endpoint", "field_type": "text", "required": true, "default_value": "http://127.0.0.1:1/fail" }
            ],
            "request": {
                "method": "POST",
                "url": "{{config.endpoint}}",
                "body": "{\"text\": {{json:text}}}"
            },
            "response": { "text_path": "data" }
        }"#;
        let backup_spec = r#"{
            "schema_version": 1,
            "id": "working-backup",
            "name": "Working Backup",
            "description": "Fallback target",
            "config_schema": [
                { "key": "endpoint", "label": "Endpoint", "field_type": "text", "required": true, "default_value": "http://127.0.0.1:2/ok" }
            ],
            "request": {
                "method": "POST",
                "url": "{{config.endpoint}}",
                "body": "{\"text\": {{json:text}}}"
            },
            "response": { "text_path": "data" }
        }"#;

        mgr.install_custom_plugin(broken_spec).unwrap();
        mgr.install_custom_plugin(backup_spec).unwrap();
        mgr.set_plugin_enabled("google-free", false).unwrap();
        mgr.set_plugin_default("broken-primary").unwrap();

        // Configured primary should fall back to enabled & configured backup
        assert_eq!(
            mgr.fallback_candidates("broken-primary"),
            vec!["working-backup".to_string()]
        );

        // Unconfigured primary (volcengine without API keys) must NOT silently fall back
        mgr.set_plugin_default("volcengine").unwrap();
        assert!(mgr.fallback_candidates("volcengine").is_empty());

        // Disabled backup should be skipped
        mgr.set_plugin_enabled("working-backup", false).unwrap();
        assert!(mgr.fallback_candidates("broken-primary").is_empty());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn glossary_protects_restores_and_persists() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_glossary_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mgr = TranslateManager::new(&dir).unwrap();
        let saved = mgr
            .save_glossary(vec![
                GlossaryEntry {
                    source: "PinClip".to_string(),
                    target: "".to_string(),
                },
                GlossaryEntry {
                    source: "Prompt".to_string(),
                    target: "提示词".to_string(),
                },
                GlossaryEntry {
                    source: "go".to_string(),
                    target: "Go语言".to_string(),
                },
            ])
            .unwrap();
        assert_eq!(saved.len(), 3);
        assert_eq!(mgr.list_glossary().len(), 3);

        // Word-boundary check: "good" must NOT match "go", while "PinClip" and "prompt" match.
        let src = "PinClip has a good prompt editor";
        let matched = matched_glossary_entries(src, &saved);
        assert_eq!(matched.len(), 2);

        let (protected, map) = protect_glossary_terms(src, &matched);
        assert!(!protected.contains("PinClip"));
        assert!(!protected.to_ascii_lowercase().contains("prompt"));
        assert!(protected.contains("good"));

        // Simulate MT engine lowercasing placeholder tokens.
        let simulated_mt = protected.replace("PCG", "pcg");
        let restored = restore_glossary_terms(&simulated_mt, &map);
        assert!(restored.contains("PinClip"));
        assert!(restored.contains("提示词"));
        assert!(restored.contains("good"));

        let _ = fs::remove_dir_all(dir);
    }
}
