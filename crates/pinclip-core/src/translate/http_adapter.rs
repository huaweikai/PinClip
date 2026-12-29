use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex, OnceLock};
use std::time::{Duration, Instant};

use chrono::Utc;
use reqwest::{Client, Method};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use tokio::sync::{Mutex as AsyncMutex, Semaphore};
use tokio::task::JoinSet;

use super::{
    BatchTranslateOutput, GlossaryEntry, PluginFieldSpec, PluginFieldType, TranslateExtras,
    TranslateOutput,
};

/// Returns true when the custom HTTP plugin looks like an LLM chat/prompt endpoint
/// (OpenAI/DeepSeek/Ollama `messages` array, Anthropic `system` prompt, or explicit
/// `{{scene_instruction}}` template token).
pub fn is_llm_spec(spec: &CustomHttpPluginSpec) -> bool {
    let Some(body) = spec.request.body.as_deref() else {
        return false;
    };
    body.contains("\"messages\"")
        || body.contains("\"system\"")
        || body.contains("scene_instruction")
}

pub fn uses_glossary_token(spec: &CustomHttpPluginSpec) -> bool {
    spec.request
        .body
        .as_deref()
        .map(|b| b.contains("glossary"))
        .unwrap_or(false)
}

/// Returns true when the custom HTTP plugin can stream token-by-token via SSE or NDJSON.
/// Explicit `response.stream: false` opts out; `Some(true)` opts in; `None` auto-enables
/// for standard LLM chat templates (OpenAI / DeepSeek / Ollama / Anthropic).
pub fn supports_streaming(spec: &CustomHttpPluginSpec) -> bool {
    match spec.response.stream {
        Some(false) => false,
        Some(true) => true,
        None => is_llm_spec(spec),
    }
}

fn effective_stream_delta_path(spec: &CustomHttpPluginSpec) -> &str {
    if let Some(p) = spec
        .response
        .stream_delta_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return p;
    }
    match spec.response.text_path.trim() {
        "choices.0.message.content" => "choices.0.delta.content",
        "message.content" => "message.content",
        "content.0.text" => "delta.text",
        other => other,
    }
}

/// Merges optional JSON-object config fields listed in `spec.request.merge_body_fields`
/// into the root JSON request body. Empty config values are skipped cleanly so strict APIs
/// never receive unknown keys; invalid JSON surfaces a clear error naming the field.
fn merge_config_body_fields(
    spec: &CustomHttpPluginSpec,
    rendered_body: String,
    effective_cfg: &HashMap<String, String>,
) -> Result<String, String> {
    if spec.request.merge_body_fields.is_empty() {
        return Ok(rendered_body);
    }

    let mut non_empty: Vec<(&str, &str)> = Vec::new();
    for key in &spec.request.merge_body_fields {
        let k = key.trim();
        if k.is_empty() {
            continue;
        }
        if let Some(raw) = effective_cfg.get(k).map(|s| s.trim()).filter(|s| !s.is_empty()) {
            non_empty.push((k, raw));
        }
    }
    if non_empty.is_empty() {
        return Ok(rendered_body);
    }

    let mut root: Value = serde_json::from_str(&rendered_body).map_err(|e| {
        format!(
            "插件「{}」请求体不是合法 JSON，无法合并额外参数: {e}",
            spec.name
        )
    })?;
    let Some(root_obj) = root.as_object_mut() else {
        return Err(format!(
            "插件「{}」请求体顶层必须是 JSON 对象才能使用 merge_body_fields",
            spec.name
        ));
    };

    for (key, raw_json) in non_empty {
        let field_label = spec
            .config_schema
            .iter()
            .find(|f| f.key == key)
            .map(|f| f.label.as_str())
            .unwrap_or(key);
        let parsed: Value = serde_json::from_str(raw_json).map_err(|e| {
            format!(
                "插件「{}」配置项「{}」不是合法 JSON 对象: {e}",
                spec.name, field_label
            )
        })?;
        let Some(extra_obj) = parsed.as_object() else {
            return Err(format!(
                "插件「{}」配置项「{}」必须是 JSON 对象（例如 {{\"thinking\":{{\"type\":\"disabled\"}}}}）",
                spec.name, field_label
            ));
        };
        for (ek, ev) in extra_obj {
            root_obj.insert(ek.clone(), ev.clone());
        }
    }

    serde_json::to_string(&root).map_err(|e| format!("序列化合并后的请求体失败: {e}"))
}

fn inject_stream_true_into_body(rendered_body: String) -> String {
    let Ok(mut root) = serde_json::from_str::<Value>(&rendered_body) else {
        return rendered_body;
    };
    if let Some(obj) = root.as_object_mut() {
        obj.insert("stream".to_string(), Value::Bool(true));
        return serde_json::to_string(&root).unwrap_or(rendered_body);
    }
    rendered_body
}

#[derive(Debug, PartialEq, Eq)]
enum StreamLineOutcome {
    Delta(String),
    Done,
    Error(String),
    Ignore,
}

fn parse_stream_line(
    line: &str,
    delta_path: &str,
    fallback_text_path: &str,
    resp_spec: &CustomHttpResponseSpec,
) -> StreamLineOutcome {
    let trimmed = line.trim();
    if trimmed.is_empty()
        || trimmed.starts_with(':')
        || trimmed.starts_with("event:")
        || trimmed.starts_with("id:")
        || trimmed.starts_with("retry:")
    {
        return StreamLineOutcome::Ignore;
    }
    let payload = if let Some(rest) = trimmed.strip_prefix("data:") {
        rest.trim()
    } else if trimmed.starts_with('{') {
        trimmed
    } else {
        return StreamLineOutcome::Ignore;
    };
    if payload.is_empty() {
        return StreamLineOutcome::Ignore;
    }
    if payload == "[DONE]" {
        return StreamLineOutcome::Done;
    }
    let Ok(json) = serde_json::from_str::<Value>(payload) else {
        return StreamLineOutcome::Ignore;
    };
    if let Some((code, msg)) = extract_api_error(&json, resp_spec) {
        let detail = msg.map(|m| format!("[{code}] {m}")).unwrap_or(code);
        return StreamLineOutcome::Error(detail);
    }
    if let Some(err_val) = json.get("error") {
        if let Some(msg) = err_val
            .get("message")
            .and_then(Value::as_str)
            .or_else(|| err_val.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return StreamLineOutcome::Error(msg.to_string());
        }
    }
    if let Some(piece) = extract_json_path(&json, delta_path).and_then(value_to_string) {
        if !piece.is_empty() {
            return StreamLineOutcome::Delta(piece);
        }
    }
    if delta_path != fallback_text_path {
        if let Some(piece) = extract_json_path(&json, fallback_text_path).and_then(value_to_string)
        {
            if !piece.is_empty() {
                return StreamLineOutcome::Delta(piece);
            }
        }
    }
    // Ollama NDJSON signals completion via `"done": true`
    if json.get("done").and_then(Value::as_bool) == Some(true) {
        return StreamLineOutcome::Done;
    }
    StreamLineOutcome::Ignore
}

const MAX_DEBUG_LOG_ENTRIES: usize = 50;
const MAX_DEBUG_BODY_CHARS: usize = 4096;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginDebugLogEntry {
    pub id: u64,
    pub timestamp_ms: i64,
    pub plugin_id: String,
    pub plugin_name: String,
    /// `"auth"` or `"translate"`
    pub stage: String,
    pub method: String,
    pub url: String,
    pub headers: HashMap<String, String>,
    pub request_body: Option<String>,
    pub status: Option<u16>,
    pub duration_ms: u64,
    pub response_body: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginDebugLogState {
    pub enabled: bool,
    pub logs: Vec<PluginDebugLogEntry>,
}

static DEBUG_LOGGING_ENABLED: AtomicBool = AtomicBool::new(false);
static DEBUG_LOG_NEXT_ID: AtomicU64 = AtomicU64::new(1);
static DEBUG_LOG_ENTRIES: OnceLock<StdMutex<VecDeque<PluginDebugLogEntry>>> = OnceLock::new();

fn debug_log_store() -> &'static StdMutex<VecDeque<PluginDebugLogEntry>> {
    DEBUG_LOG_ENTRIES.get_or_init(|| StdMutex::new(VecDeque::with_capacity(MAX_DEBUG_LOG_ENTRIES)))
}

pub fn is_debug_logging_enabled() -> bool {
    DEBUG_LOGGING_ENABLED.load(Ordering::Relaxed)
}

pub fn set_debug_logging_enabled(enabled: bool) -> PluginDebugLogState {
    DEBUG_LOGGING_ENABLED.store(enabled, Ordering::SeqCst);
    debug_log_state()
}

pub fn debug_log_state() -> PluginDebugLogState {
    let logs = debug_log_store()
        .lock()
        .map(|q| q.iter().cloned().collect())
        .unwrap_or_default();
    PluginDebugLogState {
        enabled: is_debug_logging_enabled(),
        logs,
    }
}

pub fn clear_debug_logs() -> PluginDebugLogState {
    if let Ok(mut q) = debug_log_store().lock() {
        q.clear();
    }
    debug_log_state()
}

fn collect_secret_values(
    schema: &[PluginFieldSpec],
    effective_cfg: &HashMap<String, String>,
    auth_token: Option<&str>,
) -> Vec<String> {
    let mut secrets: Vec<String> = Vec::new();
    for field in schema {
        if field.field_type == PluginFieldType::Secret {
            if let Some(val) = effective_cfg.get(&field.key) {
                let trimmed = val.trim();
                if trimmed.len() >= 4 {
                    secrets.push(trimmed.to_string());
                    let encoded = url_encode_component(trimmed);
                    if encoded != trimmed {
                        secrets.push(encoded);
                    }
                }
            }
        }
    }
    if let Some(tok) = auth_token {
        let trimmed = tok.trim();
        if trimmed.len() >= 4 {
            secrets.push(trimmed.to_string());
            let encoded = url_encode_component(trimmed);
            if encoded != trimmed {
                secrets.push(encoded);
            }
        }
    }
    secrets.sort_by_key(|a| std::cmp::Reverse(a.len()));
    secrets.dedup();
    secrets
}

fn mask_secret(s: &str) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() > 12 {
        let head: String = chars[..4].iter().collect();
        let tail: String = chars[chars.len() - 4..].iter().collect();
        format!("{head}...{tail}")
    } else {
        "***".to_string()
    }
}

fn redact_text(input: &str, secrets: &[String]) -> String {
    let mut out = input.to_string();
    for secret in secrets {
        if !secret.is_empty() && out.contains(secret.as_str()) {
            out = out.replace(secret.as_str(), &mask_secret(secret));
        }
    }
    out
}

fn truncate_debug_text(input: &str) -> String {
    let count = input.chars().count();
    if count <= MAX_DEBUG_BODY_CHARS {
        input.to_string()
    } else {
        let prefix: String = input.chars().take(MAX_DEBUG_BODY_CHARS).collect();
        format!("{prefix}... [truncated, {count} chars]")
    }
}

#[allow(clippy::too_many_arguments)]
fn record_debug_log(
    plugin_id: &str,
    plugin_name: &str,
    stage: &str,
    method: &str,
    url: &str,
    headers: &[(String, String)],
    request_body: Option<&str>,
    status: Option<u16>,
    duration_ms: u64,
    response_body: Option<&str>,
    error: Option<&str>,
    secrets: &[String],
) {
    if !is_debug_logging_enabled() {
        return;
    }
    let safe_url = redact_text(url, secrets);
    let safe_headers: HashMap<String, String> = headers
        .iter()
        .map(|(k, v)| (k.clone(), redact_text(v, secrets)))
        .collect();
    let safe_req_body = request_body.map(|b| truncate_debug_text(&redact_text(b, secrets)));
    let safe_resp_body = response_body.map(|b| truncate_debug_text(&redact_text(b, secrets)));
    let safe_err = error.map(|e| redact_text(e, secrets));

    let entry = PluginDebugLogEntry {
        id: DEBUG_LOG_NEXT_ID.fetch_add(1, Ordering::Relaxed),
        timestamp_ms: Utc::now().timestamp_millis(),
        plugin_id: plugin_id.to_string(),
        plugin_name: plugin_name.to_string(),
        stage: stage.to_string(),
        method: method.to_string(),
        url: safe_url.clone(),
        headers: safe_headers.clone(),
        request_body: safe_req_body.clone(),
        status,
        duration_ms,
        response_body: safe_resp_body.clone(),
        error: safe_err.clone(),
    };

    eprintln!(
        "[PinClip Plugin Debug] [{stage}] {plugin_id} {method} {safe_url} -> status={:?} ({duration_ms}ms)",
        status
    );
    if !safe_headers.is_empty() {
        let mut sorted: Vec<(&String, &String)> = safe_headers.iter().collect();
        sorted.sort_by(|a, b| a.0.cmp(b.0));
        let header_line = sorted
            .into_iter()
            .map(|(k, v)| format!("{k}: {v}"))
            .collect::<Vec<_>>()
            .join(" | ");
        eprintln!("  headers: {header_line}");
    }
    if let Some(body) = &safe_req_body {
        eprintln!("  request: {body}");
    }
    if let Some(resp) = &safe_resp_body {
        eprintln!("  response: {resp}");
    }
    if let Some(err) = &safe_err {
        eprintln!("  error: {err}");
    }

    if let Ok(mut q) = debug_log_store().lock() {
        while q.len() >= MAX_DEBUG_LOG_ENTRIES {
            q.pop_front();
        }
        q.push_back(entry);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CustomHttpAuthSpec {
    #[serde(default = "default_post")]
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: HashMap<String, String>,
    #[serde(default)]
    pub body: Option<String>,
    /// Dot/index path to the token string in the auth response JSON (e.g. `access_token`).
    pub token_path: String,
    /// Optional dot/index path to token TTL in seconds (e.g. `expires_in`).
    #[serde(default)]
    pub expires_in_path: Option<String>,
    /// Optional dot/index path to an error message in the auth response JSON (e.g. `error_description`).
    #[serde(default)]
    pub error_path: Option<String>,
    /// API error codes (matched against `response.error_code_path`) that invalidate the cached token and trigger one retry.
    #[serde(default)]
    pub retry_error_codes: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CustomHttpRequestSpec {
    #[serde(default = "default_post")]
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: HashMap<String, String>,
    #[serde(default)]
    pub body: Option<String>,
    /// Optional list of config field keys whose non-empty JSON object values are shallow-merged
    /// into the top-level JSON request body (e.g. `["thinking", "extra_body"]`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub merge_body_fields: Vec<String>,
}

fn default_post() -> String {
    "POST".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CustomHttpResponseSpec {
    #[serde(default)]
    pub text_path: String,
    /// Separator used when `text_path` contains a `*` wildcard over a JSON array (defaults to `\n`).
    #[serde(default)]
    pub text_join: Option<String>,
    #[serde(default)]
    pub detected_lang_path: Option<String>,
    /// Optional JSON path to an API-level error code (non-empty and non-`"0"` indicates failure even on HTTP 200).
    #[serde(default)]
    pub error_code_path: Option<String>,
    /// Optional JSON path to an API-level error message.
    #[serde(default)]
    pub error_msg_path: Option<String>,
    /// Enables SSE / NDJSON streaming (`None` auto-enables for LLM chat specs; `Some(false)` forces non-streaming).
    #[serde(default)]
    pub stream: Option<bool>,
    /// JSON path to each streamed text delta inside an SSE/NDJSON chunk (e.g. `choices.0.delta.content`).
    #[serde(default)]
    pub stream_delta_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CustomHttpPluginSpec {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    pub id: String,
    pub name: String,
    #[serde(default = "default_version")]
    pub version: String,
    #[serde(default)]
    pub author: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub max_concurrency: Option<usize>,
    #[serde(default)]
    pub config_schema: Vec<PluginFieldSpec>,
    #[serde(default)]
    pub lang_map: HashMap<String, String>,
    #[serde(default)]
    pub auth: Option<CustomHttpAuthSpec>,
    pub request: CustomHttpRequestSpec,
    pub response: CustomHttpResponseSpec,
}

struct CachedAuthToken {
    token: String,
    expires_at: Instant,
}

static AUTH_TOKEN_CACHE: OnceLock<AsyncMutex<HashMap<String, CachedAuthToken>>> = OnceLock::new();

fn auth_token_cache() -> &'static AsyncMutex<HashMap<String, CachedAuthToken>> {
    AUTH_TOKEN_CACHE.get_or_init(|| AsyncMutex::new(HashMap::new()))
}

fn default_schema_version() -> u32 {
    1
}

fn default_version() -> String {
    "1.0.0".to_string()
}

impl CustomHttpPluginSpec {
    pub fn validate(&self) -> Result<(), String> {
        let id = self.id.trim();
        if id.is_empty() {
            return Err("插件 id 不能为空".to_string());
        }
        if !id
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
        {
            return Err("插件 id 仅允许小写字母、数字、- 和 _".to_string());
        }
        if matches!(id, "google-free" | "volcengine") {
            return Err(format!("插件 id \"{id}\" 与内置插件冲突，请换一个名称"));
        }
        if self.name.trim().is_empty() {
            return Err("插件名称 (name) 不能为空".to_string());
        }
        if self.request.url.trim().is_empty() {
            return Err("插件请求地址 (request.url) 不能为空".to_string());
        }
        let method = self.request.method.trim().to_uppercase();
        if !matches!(method.as_str(), "GET" | "POST" | "PUT") {
            return Err(format!(
                "不支持的 HTTP 方法: {method}（仅支持 GET / POST / PUT）"
            ));
        }
        if let Some(auth) = &self.auth {
            if auth.url.trim().is_empty() {
                return Err("插件鉴权地址 (auth.url) 不能为空".to_string());
            }
            let auth_method = auth.method.trim().to_uppercase();
            if !matches!(auth_method.as_str(), "GET" | "POST" | "PUT") {
                return Err(format!(
                    "不支持的鉴权 HTTP 方法: {auth_method}（仅支持 GET / POST / PUT）"
                ));
            }
            if auth.token_path.trim().is_empty() {
                return Err("插件鉴权字段路径 (auth.token_path) 不能为空".to_string());
            }
        }
        Ok(())
    }
}

enum ExecuteError {
    RetryableAuth(String),
    Fatal(String),
}

pub async fn translate_one(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    text: &str,
    source_lang: Option<&str>,
    target_lang: &str,
) -> Result<TranslateOutput, String> {
    let extras = TranslateExtras::default();
    translate_one_with_extras(client, spec, config, text, source_lang, target_lang, &extras).await
}

pub async fn translate_one_with_extras(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    text: &str,
    source_lang: Option<&str>,
    target_lang: &str,
    extras: &TranslateExtras,
) -> Result<TranslateOutput, String> {
    for field in &spec.config_schema {
        if field.required {
            let val = effective_config_val(config, field);
            if val.trim().is_empty() {
                return Err(format!(
                    "插件「{}」缺少必填配置项「{}」，请在设置页配置",
                    spec.name, field.label
                ));
            }
        }
    }

    let mut effective_cfg = HashMap::new();
    for (k, v) in config {
        effective_cfg.insert(k.clone(), v.clone());
    }
    for field in &spec.config_schema {
        effective_cfg.insert(field.key.clone(), effective_config_val(config, field));
    }

    let raw_source = source_lang.unwrap_or("auto");
    let mapped_source = spec
        .lang_map
        .get(raw_source)
        .map(String::as_str)
        .unwrap_or(raw_source);
    let mapped_target = spec
        .lang_map
        .get(target_lang)
        .map(String::as_str)
        .unwrap_or(target_lang);

    let mut auth_token = if let Some(auth) = &spec.auth {
        Some(
            resolve_auth_token(
                client,
                spec,
                auth,
                &effective_cfg,
                false,
            )
            .await?,
        )
    } else {
        None
    };

    match execute_translate_request(
        client,
        spec,
        &effective_cfg,
        auth_token.as_deref(),
        text,
        mapped_source,
        mapped_target,
        extras,
    )
    .await
    {
        Ok(out) => Ok(out),
        Err(ExecuteError::RetryableAuth(_)) if spec.auth.is_some() => {
            let auth = spec.auth.as_ref().unwrap();
            auth_token = Some(
                resolve_auth_token(
                    client,
                    spec,
                    auth,
                    &effective_cfg,
                    true,
                )
                .await?,
            );
            execute_translate_request(
                client,
                spec,
                &effective_cfg,
                auth_token.as_deref(),
                text,
                mapped_source,
                mapped_target,
                extras,
            )
            .await
            .map_err(|e| match e {
                ExecuteError::RetryableAuth(msg) | ExecuteError::Fatal(msg) => msg,
            })
        }
        Err(ExecuteError::RetryableAuth(msg)) | Err(ExecuteError::Fatal(msg)) => Err(msg),
    }
}

#[allow(clippy::too_many_arguments)]
async fn execute_translate_request(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    effective_cfg: &HashMap<String, String>,
    auth_token: Option<&str>,
    text: &str,
    mapped_source: &str,
    mapped_target: &str,
    extras: &TranslateExtras,
) -> Result<TranslateOutput, ExecuteError> {
    let scene_str = extras
        .scene
        .instruction(mapped_target)
        .unwrap_or_default();
    let glossary_str = format_glossary_prompt(&extras.glossary);

    let url = render_template_full(
        &spec.request.url,
        text,
        mapped_source,
        mapped_target,
        effective_cfg,
        auth_token,
        &scene_str,
        &glossary_str,
    );
    if !url.starts_with("http://") && !url.starts_with("https://") {
        return Err(ExecuteError::Fatal(format!(
            "插件请求地址必须以 http:// 或 https:// 开头: {url}"
        )));
    }

    let method_str = spec.request.method.trim().to_uppercase();
    let method = Method::from_bytes(method_str.as_bytes())
        .map_err(|e| ExecuteError::Fatal(format!("无效 HTTP 方法: {e}")))?;

    let mut rendered_headers: Vec<(String, String)> = Vec::new();
    let mut req_builder = client.request(method, &url);
    for (k, v) in &spec.request.headers {
        let rendered = render_template_full(
            v,
            text,
            mapped_source,
            mapped_target,
            effective_cfg,
            auth_token,
            &scene_str,
            &glossary_str,
        );
        if !rendered.trim().is_empty() {
            req_builder = req_builder.header(k, &rendered);
            rendered_headers.push((k.clone(), rendered));
        }
    }

    let rendered_body = match spec.request.body.as_deref() {
        Some(body_tpl) => {
            let base = render_template_full(
                body_tpl,
                text,
                mapped_source,
                mapped_target,
                effective_cfg,
                auth_token,
                &scene_str,
                &glossary_str,
            );
            let with_extras =
                inject_llm_extras_if_needed(body_tpl, base, &scene_str, &glossary_str);
            let merged = merge_config_body_fields(spec, with_extras, effective_cfg)
                .map_err(ExecuteError::Fatal)?;
            Some(merged)
        }
        None => None,
    };
    if let Some(body) = &rendered_body {
        req_builder = req_builder.body(body.clone());
    }

    let secrets = if is_debug_logging_enabled() {
        collect_secret_values(&spec.config_schema, effective_cfg, auth_token)
    } else {
        Vec::new()
    };
    let started = Instant::now();

    let resp = match req_builder.send().await {
        Ok(r) => r,
        Err(e) => {
            let msg = format!("插件「{}」网络请求失败: {e}", spec.name);
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                None,
                started.elapsed().as_millis() as u64,
                None,
                Some(&msg),
                &secrets,
            );
            return Err(ExecuteError::Fatal(msg));
        }
    };

    let status = resp.status();
    let raw_body = match resp.text().await {
        Ok(b) => b,
        Err(e) => {
            let msg = format!("读取插件「{}」响应失败: {e}", spec.name);
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                started.elapsed().as_millis() as u64,
                None,
                Some(&msg),
                &secrets,
            );
            return Err(ExecuteError::Fatal(msg));
        }
    };
    let elapsed_ms = started.elapsed().as_millis() as u64;

    if !status.is_success() {
        let snippet: String = raw_body.chars().take(240).collect();
        let msg = format!("插件「{}」返回 HTTP {status}: {snippet}", spec.name);
        record_debug_log(
            &spec.id,
            &spec.name,
            "translate",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            elapsed_ms,
            Some(&raw_body),
            Some(&msg),
            &secrets,
        );
        if status.as_u16() == 401 && spec.auth.is_some() {
            return Err(ExecuteError::RetryableAuth(msg));
        }
        return Err(ExecuteError::Fatal(msg));
    }

    let path = spec.response.text_path.trim();
    if path.is_empty() {
        record_debug_log(
            &spec.id,
            &spec.name,
            "translate",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            elapsed_ms,
            Some(&raw_body),
            None,
            &secrets,
        );
        return Ok(TranslateOutput {
            translated_text: raw_body.trim().to_string(),
            detected_source_lang: None,
            dictionary: None,
        });
    }

    let json: Value = match serde_json::from_str(&raw_body) {
        Ok(v) => v,
        Err(e) => {
            let msg = format!("插件「{}」响应不是有效 JSON: {e}", spec.name);
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                elapsed_ms,
                Some(&raw_body),
                Some(&msg),
                &secrets,
            );
            return Err(ExecuteError::Fatal(msg));
        }
    };

    if let Some((code, msg)) = extract_api_error(&json, &spec.response) {
        let formatted = if let Some(m) = msg {
            format!("插件「{}」接口报错 [{code}]: {m}", spec.name)
        } else {
            format!("插件「{}」接口报错 [{code}]", spec.name)
        };
        record_debug_log(
            &spec.id,
            &spec.name,
            "translate",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            elapsed_ms,
            Some(&raw_body),
            Some(&formatted),
            &secrets,
        );
        let should_retry = spec
            .auth
            .as_ref()
            .map(|a| a.retry_error_codes.iter().any(|c| c.trim() == code))
            .unwrap_or(false);
        if should_retry {
            return Err(ExecuteError::RetryableAuth(formatted));
        }
        return Err(ExecuteError::Fatal(formatted));
    }

    let join_sep = spec.response.text_join.as_deref().unwrap_or("\n");
    let translated_text = match extract_json_text(&json, path, join_sep).map(|s| s.trim().to_string()) {
        Some(t) => t,
        None => {
            let msg = format!("插件「{}」未能按路径 \"{path}\" 提取译文", spec.name);
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                elapsed_ms,
                Some(&raw_body),
                Some(&msg),
                &secrets,
            );
            return Err(ExecuteError::Fatal(msg));
        }
    };

    record_debug_log(
        &spec.id,
        &spec.name,
        "translate",
        &method_str,
        &url,
        &rendered_headers,
        rendered_body.as_deref(),
        Some(status.as_u16()),
        elapsed_ms,
        Some(&raw_body),
        None,
        &secrets,
    );

    let detected_source_lang = spec
        .response
        .detected_lang_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .and_then(|p| extract_json_path(&json, p))
        .and_then(value_to_string)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("auto"))
        .map(|s| super::normalize_lang_code(&s));

    Ok(TranslateOutput {
        translated_text,
        detected_source_lang,
        dictionary: None,
    })
}

/// Streams a single translation via SSE (`data: {...}`) or NDJSON (e.g. Ollama),
/// invoking `on_delta` for each incremental token. Gracefully falls back to parsing
/// a standard JSON response if the server returns `application/json`.
#[allow(clippy::too_many_arguments)]
pub async fn translate_one_stream<F>(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    text: &str,
    source_lang: Option<&str>,
    target_lang: &str,
    extras: &TranslateExtras,
    mut on_delta: F,
) -> Result<TranslateOutput, String>
where
    F: FnMut(&str),
{
    for field in &spec.config_schema {
        if field.required {
            let val = effective_config_val(config, field);
            if val.trim().is_empty() {
                return Err(format!(
                    "插件「{}」缺少必填配置项「{}」，请在设置页配置",
                    spec.name, field.label
                ));
            }
        }
    }

    let mut effective_cfg = HashMap::new();
    for (k, v) in config {
        effective_cfg.insert(k.clone(), v.clone());
    }
    for field in &spec.config_schema {
        effective_cfg.insert(field.key.clone(), effective_config_val(config, field));
    }

    let raw_source = source_lang.unwrap_or("auto");
    let mapped_source = spec
        .lang_map
        .get(raw_source)
        .map(String::as_str)
        .unwrap_or(raw_source);
    let mapped_target = spec
        .lang_map
        .get(target_lang)
        .map(String::as_str)
        .unwrap_or(target_lang);

    let auth_token = if let Some(auth) = &spec.auth {
        Some(resolve_auth_token(client, spec, auth, &effective_cfg, false).await?)
    } else {
        None
    };

    let scene_str = extras
        .scene
        .instruction(mapped_target)
        .unwrap_or_default();
    let glossary_str = format_glossary_prompt(&extras.glossary);

    let url = render_template_full(
        &spec.request.url,
        text,
        mapped_source,
        mapped_target,
        &effective_cfg,
        auth_token.as_deref(),
        &scene_str,
        &glossary_str,
    );
    if !url.starts_with("http://") && !url.starts_with("https://") {
        return Err(format!("插件请求地址必须以 http:// 或 https:// 开头: {url}"));
    }

    let method_str = spec.request.method.trim().to_uppercase();
    let method = Method::from_bytes(method_str.as_bytes())
        .map_err(|e| format!("无效 HTTP 方法: {e}"))?;

    let mut rendered_headers: Vec<(String, String)> = Vec::new();
    let mut req_builder = client.request(method, &url);
    for (k, v) in &spec.request.headers {
        let rendered = render_template_full(
            v,
            text,
            mapped_source,
            mapped_target,
            &effective_cfg,
            auth_token.as_deref(),
            &scene_str,
            &glossary_str,
        );
        if !rendered.trim().is_empty() {
            req_builder = req_builder.header(k, &rendered);
            rendered_headers.push((k.clone(), rendered));
        }
    }

    let rendered_body = match spec.request.body.as_deref() {
        Some(body_tpl) => {
            let base = render_template_full(
                body_tpl,
                text,
                mapped_source,
                mapped_target,
                &effective_cfg,
                auth_token.as_deref(),
                &scene_str,
                &glossary_str,
            );
            let with_extras =
                inject_llm_extras_if_needed(body_tpl, base, &scene_str, &glossary_str);
            let merged = merge_config_body_fields(spec, with_extras, &effective_cfg)?;
            Some(inject_stream_true_into_body(merged))
        }
        None => None,
    };
    if let Some(body) = &rendered_body {
        req_builder = req_builder.body(body.clone());
    }

    let secrets = if is_debug_logging_enabled() {
        collect_secret_values(&spec.config_schema, &effective_cfg, auth_token.as_deref())
    } else {
        Vec::new()
    };
    let started = Instant::now();

    let resp_result = tokio::time::timeout(Duration::from_secs(45), req_builder.send()).await;
    let mut resp = match resp_result {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => {
            let msg = format!("插件「{}」网络请求失败: {e}", spec.name);
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                None,
                started.elapsed().as_millis() as u64,
                None,
                Some(&msg),
                &secrets,
            );
            return Err(msg);
        }
        Err(_) => {
            let msg = format!("插件「{}」等待响应头超时（45s）", spec.name);
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                None,
                started.elapsed().as_millis() as u64,
                None,
                Some(&msg),
                &secrets,
            );
            return Err(msg);
        }
    };

    let status = resp.status();
    if !status.is_success() {
        let raw_body = resp.text().await.unwrap_or_default();
        let snippet: String = raw_body.chars().take(240).collect();
        let msg = format!("插件「{}」返回 HTTP {status}: {snippet}", spec.name);
        record_debug_log(
            &spec.id,
            &spec.name,
            "translate",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            started.elapsed().as_millis() as u64,
            Some(&raw_body),
            Some(&msg),
            &secrets,
        );
        return Err(msg);
    }

    let content_type = resp
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();

    let is_plain_json = content_type.contains("application/json")
        && !content_type.contains("ndjson")
        && !content_type.contains("event-stream");

    if is_plain_json {
        // Server ignored `stream: true` and replied with a single JSON object.
        let raw_body = match tokio::time::timeout(Duration::from_secs(60), resp.text()).await {
            Ok(Ok(b)) => b,
            Ok(Err(e)) => {
                let msg = format!("读取插件「{}」响应失败: {e}", spec.name);
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    started.elapsed().as_millis() as u64,
                    None,
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
            Err(_) => {
                let msg = format!("读取插件「{}」响应超时（60s）", spec.name);
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    started.elapsed().as_millis() as u64,
                    None,
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
        };
        let elapsed_ms = started.elapsed().as_millis() as u64;
        let json: Value = match serde_json::from_str(&raw_body) {
            Ok(v) => v,
            Err(e) => {
                let msg = format!("插件「{}」响应不是有效 JSON: {e}", spec.name);
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    elapsed_ms,
                    Some(&raw_body),
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
        };
        if let Some((code, msg)) = extract_api_error(&json, &spec.response) {
            let formatted = if let Some(m) = msg {
                format!("插件「{}」接口报错 [{code}]: {m}", spec.name)
            } else {
                format!("插件「{}」接口报错 [{code}]", spec.name)
            };
            record_debug_log(
                &spec.id,
                &spec.name,
                "translate",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                elapsed_ms,
                Some(&raw_body),
                Some(&formatted),
                &secrets,
            );
            return Err(formatted);
        }
        let path = spec.response.text_path.trim();
        let join_sep = spec.response.text_join.as_deref().unwrap_or("\n");
        let translated = match extract_json_text(&json, path, join_sep)
            .map(|s| s.trim().to_string())
        {
            Some(t) => t,
            None => {
                let msg = format!("插件「{}」未能按路径 \"{path}\" 提取译文", spec.name);
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    elapsed_ms,
                    Some(&raw_body),
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
        };
        if !translated.is_empty() {
            on_delta(&translated);
        }
        record_debug_log(
            &spec.id,
            &spec.name,
            "translate",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            elapsed_ms,
            Some(&raw_body),
            None,
            &secrets,
        );
        return Ok(TranslateOutput {
            translated_text: translated,
            detected_source_lang: None,
            dictionary: None,
        });
    }

    let delta_path = effective_stream_delta_path(spec);
    let fallback_path = spec.response.text_path.trim();
    let mut byte_buf: Vec<u8> = Vec::with_capacity(4096);
    let mut raw_capture: Vec<u8> = Vec::new();
    const MAX_RAW_CAPTURE: usize = 64 * 1024;
    let mut accumulated = String::new();
    let mut stream_done = false;

    while !stream_done {
        let next_chunk = match tokio::time::timeout(Duration::from_secs(60), resp.chunk()).await {
            Ok(Ok(chunk)) => chunk,
            Ok(Err(e)) => {
                let msg = format!("读取插件「{}」流式响应失败: {e}", spec.name);
                let raw_preview = if !accumulated.is_empty() {
                    accumulated.clone()
                } else {
                    String::from_utf8_lossy(&raw_capture).into_owned()
                };
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    started.elapsed().as_millis() as u64,
                    (!raw_preview.is_empty()).then_some(raw_preview.as_str()),
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
            Err(_) => {
                let msg = format!("读取插件「{}」流式响应超时（60s 无新数据）", spec.name);
                let raw_preview = if !accumulated.is_empty() {
                    accumulated.clone()
                } else {
                    String::from_utf8_lossy(&raw_capture).into_owned()
                };
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    started.elapsed().as_millis() as u64,
                    (!raw_preview.is_empty()).then_some(raw_preview.as_str()),
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
        };
        let Some(chunk) = next_chunk else {
            break;
        };
        if accumulated.is_empty() && raw_capture.len() < MAX_RAW_CAPTURE {
            let take = (MAX_RAW_CAPTURE - raw_capture.len()).min(chunk.len());
            raw_capture.extend_from_slice(&chunk[..take]);
        }
        byte_buf.extend_from_slice(&chunk);

        while let Some(pos) = byte_buf.iter().position(|&b| b == b'\n') {
            let line_bytes: Vec<u8> = byte_buf.drain(..=pos).collect();
            let line = String::from_utf8_lossy(&line_bytes);
            match parse_stream_line(&line, delta_path, fallback_path, &spec.response) {
                StreamLineOutcome::Delta(piece) => {
                    accumulated.push_str(&piece);
                    on_delta(&piece);
                }
                StreamLineOutcome::Done => {
                    stream_done = true;
                    break;
                }
                StreamLineOutcome::Error(err_detail) => {
                    let msg = format!("插件「{}」流式报错: {err_detail}", spec.name);
                    record_debug_log(
                        &spec.id,
                        &spec.name,
                        "translate",
                        &method_str,
                        &url,
                        &rendered_headers,
                        rendered_body.as_deref(),
                        Some(status.as_u16()),
                        started.elapsed().as_millis() as u64,
                        Some(&line),
                        Some(&msg),
                        &secrets,
                    );
                    return Err(msg);
                }
                StreamLineOutcome::Ignore => {}
            }
        }
    }

    if !stream_done && !byte_buf.is_empty() {
        let tail = String::from_utf8_lossy(&byte_buf);
        match parse_stream_line(&tail, delta_path, fallback_path, &spec.response) {
            StreamLineOutcome::Delta(piece) => {
                accumulated.push_str(&piece);
                on_delta(&piece);
            }
            StreamLineOutcome::Error(err_detail) => {
                let msg = format!("插件「{}」流式报错: {err_detail}", spec.name);
                record_debug_log(
                    &spec.id,
                    &spec.name,
                    "translate",
                    &method_str,
                    &url,
                    &rendered_headers,
                    rendered_body.as_deref(),
                    Some(status.as_u16()),
                    started.elapsed().as_millis() as u64,
                    Some(&tail),
                    Some(&msg),
                    &secrets,
                );
                return Err(msg);
            }
            StreamLineOutcome::Done | StreamLineOutcome::Ignore => {}
        }
    }

    // Fallback: if the server returned a pretty-printed plain JSON object with a non-JSON
    // Content-Type (e.g. text/plain), try parsing the full captured payload as JSON.
    if accumulated.trim().is_empty() && !raw_capture.is_empty() {
        let raw_text = String::from_utf8_lossy(&raw_capture);
        if let Ok(json) = serde_json::from_str::<Value>(raw_text.trim()) {
            let join_sep = spec.response.text_join.as_deref().unwrap_or("\n");
            if let Some(t) = extract_json_text(&json, fallback_path, join_sep)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
            {
                accumulated = t.clone();
                on_delta(&t);
            }
        }
    }

    let final_text = accumulated.trim().to_string();
    let elapsed_ms = started.elapsed().as_millis() as u64;
    if final_text.is_empty() {
        let msg = format!("插件「{}」流式响应未返回有效译文", spec.name);
        let raw_preview = String::from_utf8_lossy(&raw_capture).into_owned();
        record_debug_log(
            &spec.id,
            &spec.name,
            "translate",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            elapsed_ms,
            (!raw_preview.is_empty()).then_some(raw_preview.as_str()),
            Some(&msg),
            &secrets,
        );
        return Err(msg);
    }

    record_debug_log(
        &spec.id,
        &spec.name,
        "translate",
        &method_str,
        &url,
        &rendered_headers,
        rendered_body.as_deref(),
        Some(status.as_u16()),
        elapsed_ms,
        Some(&final_text),
        None,
        &secrets,
    );

    Ok(TranslateOutput {
        translated_text: final_text,
        detected_source_lang: None,
        dictionary: None,
    })
}

async fn resolve_auth_token(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    auth: &CustomHttpAuthSpec,
    effective_cfg: &HashMap<String, String>,
    force_refresh: bool,
) -> Result<String, String> {
    let plugin_id = &spec.id;
    let plugin_name = &spec.name;
    let url = render_template_with_auth(&auth.url, "", "auto", "auto", effective_cfg, None);
    if !url.starts_with("http://") && !url.starts_with("https://") {
        return Err(format!(
            "插件「{plugin_name}」鉴权地址必须以 http:// 或 https:// 开头: {url}"
        ));
    }

    let method_str = auth.method.trim().to_uppercase();
    let method = Method::from_bytes(method_str.as_bytes())
        .map_err(|e| format!("无效鉴权 HTTP 方法: {e}"))?;

    let mut rendered_headers: Vec<(String, String)> = auth
        .headers
        .iter()
        .filter_map(|(k, v)| {
            let rendered = render_template_with_auth(v, "", "auto", "auto", effective_cfg, None);
            if rendered.trim().is_empty() {
                None
            } else {
                Some((k.clone(), rendered))
            }
        })
        .collect();
    rendered_headers.sort_by(|a, b| a.0.cmp(&b.0));

    let rendered_body = auth
        .body
        .as_deref()
        .map(|tpl| render_template_with_auth(tpl, "", "auto", "auto", effective_cfg, None));

    let cache_key = build_auth_cache_key(
        plugin_id,
        &method_str,
        &url,
        &rendered_headers,
        rendered_body.as_deref(),
    );

    let mut cache = auth_token_cache().lock().await;
    let now = Instant::now();
    if force_refresh {
        cache.remove(&cache_key);
    } else if let Some(entry) = cache.get(&cache_key) {
        if entry.expires_at > now {
            return Ok(entry.token.clone());
        }
        cache.remove(&cache_key);
    }

    let mut req_builder = client.request(method, &url);
    for (k, v) in &rendered_headers {
        req_builder = req_builder.header(k, v);
    }
    if let Some(body) = &rendered_body {
        req_builder = req_builder.body(body.clone());
    }

    let mut secrets = if is_debug_logging_enabled() {
        collect_secret_values(&spec.config_schema, effective_cfg, None)
    } else {
        Vec::new()
    };
    let started = Instant::now();

    let resp = match req_builder.send().await {
        Ok(r) => r,
        Err(e) => {
            let msg = format!("插件「{plugin_name}」获取鉴权 Token 失败: {e}");
            record_debug_log(
                plugin_id,
                plugin_name,
                "auth",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                None,
                started.elapsed().as_millis() as u64,
                None,
                Some(&msg),
                &secrets,
            );
            return Err(msg);
        }
    };

    let status = resp.status();
    let raw_body = match resp.text().await {
        Ok(b) => b,
        Err(e) => {
            let msg = format!("读取插件「{plugin_name}」鉴权响应失败: {e}");
            record_debug_log(
                plugin_id,
                plugin_name,
                "auth",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                started.elapsed().as_millis() as u64,
                None,
                Some(&msg),
                &secrets,
            );
            return Err(msg);
        }
    };
    let elapsed_ms = started.elapsed().as_millis() as u64;

    let parsed: Option<Value> = serde_json::from_str(&raw_body).ok();
    if !status.is_success() {
        let msg = if let Some(err_detail) = parsed
            .as_ref()
            .and_then(|json| extract_auth_error(json, auth))
        {
            format!("插件「{plugin_name}」获取鉴权 Token 失败 (HTTP {status}): {err_detail}")
        } else {
            let snippet: String = raw_body.chars().take(240).collect();
            format!("插件「{plugin_name}」获取鉴权 Token 失败 (HTTP {status}): {snippet}")
        };
        record_debug_log(
            plugin_id,
            plugin_name,
            "auth",
            &method_str,
            &url,
            &rendered_headers,
            rendered_body.as_deref(),
            Some(status.as_u16()),
            elapsed_ms,
            Some(&raw_body),
            Some(&msg),
            &secrets,
        );
        return Err(msg);
    }

    let json = match parsed {
        Some(v) => v,
        None => {
            let msg = format!("插件「{plugin_name}」鉴权响应不是有效 JSON");
            record_debug_log(
                plugin_id,
                plugin_name,
                "auth",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                elapsed_ms,
                Some(&raw_body),
                Some(&msg),
                &secrets,
            );
            return Err(msg);
        }
    };

    let token_path = auth.token_path.trim();
    let token = match extract_json_path(&json, token_path)
        .and_then(value_to_string)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    {
        Some(t) => t,
        None => {
            let msg = if let Some(err_detail) = extract_auth_error(&json, auth) {
                format!("插件「{plugin_name}」获取鉴权 Token 失败: {err_detail}")
            } else {
                format!("插件「{plugin_name}」未能按路径 \"{token_path}\" 提取鉴权 Token")
            };
            record_debug_log(
                plugin_id,
                plugin_name,
                "auth",
                &method_str,
                &url,
                &rendered_headers,
                rendered_body.as_deref(),
                Some(status.as_u16()),
                elapsed_ms,
                Some(&raw_body),
                Some(&msg),
                &secrets,
            );
            return Err(msg);
        }
    };

    if is_debug_logging_enabled() && token.len() >= 4 {
        secrets.push(token.clone());
        secrets.sort_by_key(|a| std::cmp::Reverse(a.len()));
        secrets.dedup();
    }
    record_debug_log(
        plugin_id,
        plugin_name,
        "auth",
        &method_str,
        &url,
        &rendered_headers,
        rendered_body.as_deref(),
        Some(status.as_u16()),
        elapsed_ms,
        Some(&raw_body),
        None,
        &secrets,
    );

    let ttl_secs = auth
        .expires_in_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .and_then(|p| extract_json_path(&json, p))
        .and_then(|v| {
            v.as_u64()
                .or_else(|| v.as_str().and_then(|s| s.trim().parse::<u64>().ok()))
        })
        .unwrap_or(300);

    let effective_ttl = if ttl_secs > 120 {
        (ttl_secs - 60).min(2_592_000)
    } else {
        (ttl_secs / 2).max(15)
    };

    cache.insert(
        cache_key,
        CachedAuthToken {
            token: token.clone(),
            expires_at: Instant::now() + Duration::from_secs(effective_ttl),
        },
    );

    Ok(token)
}

fn build_auth_cache_key(
    plugin_id: &str,
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: Option<&str>,
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(plugin_id.as_bytes());
    hasher.update(b"\0");
    hasher.update(method.as_bytes());
    hasher.update(b"\0");
    hasher.update(url.as_bytes());
    hasher.update(b"\0");
    for (k, v) in headers {
        hasher.update(k.as_bytes());
        hasher.update(b":");
        hasher.update(v.as_bytes());
        hasher.update(b"\0");
    }
    if let Some(b) = body {
        hasher.update(b.as_bytes());
    }
    let digest = hasher.finalize();
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn extract_auth_error(json: &Value, auth: &CustomHttpAuthSpec) -> Option<String> {
    if let Some(path) = auth.error_path.as_deref().map(str::trim).filter(|p| !p.is_empty()) {
        if let Some(msg) = extract_json_path(json, path).and_then(value_to_string) {
            let trimmed = msg.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    for fallback in ["error_description", "error_msg", "message", "error"] {
        if let Some(msg) = extract_json_path(json, fallback).and_then(value_to_string) {
            let trimmed = msg.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn extract_api_error(json: &Value, resp_spec: &CustomHttpResponseSpec) -> Option<(String, Option<String>)> {
    let code_path = resp_spec
        .error_code_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())?;
    let raw_code = extract_json_path(json, code_path).and_then(value_to_string)?;
    let code = raw_code.trim();
    if code.is_empty()
        || code == "0"
        || code.eq_ignore_ascii_case("ok")
        || code.eq_ignore_ascii_case("success")
    {
        return None;
    }
    let msg = resp_spec
        .error_msg_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .and_then(|p| extract_json_path(json, p))
        .and_then(value_to_string)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    Some((code.to_string(), msg))
}

pub async fn translate_batch(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    texts: &[String],
    source_lang: Option<&str>,
    target_lang: &str,
) -> Result<BatchTranslateOutput, String> {
    let extras = TranslateExtras::default();
    translate_batch_with_extras(client, spec, config, texts, source_lang, target_lang, &extras).await
}

pub async fn translate_batch_with_extras(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    texts: &[String],
    source_lang: Option<&str>,
    target_lang: &str,
    extras: &TranslateExtras,
) -> Result<BatchTranslateOutput, String> {
    if texts.is_empty() {
        return Ok(BatchTranslateOutput {
            translations: Vec::new(),
            detected_source_lang: None,
            dictionary: None,
        });
    }

    if texts.len() == 1 {
        let one =
            translate_one_with_extras(client, spec, config, &texts[0], source_lang, target_lang, extras)
                .await?;
        return Ok(BatchTranslateOutput {
            translations: vec![one.translated_text],
            detected_source_lang: one.detected_source_lang,
            dictionary: one.dictionary,
        });
    }

    let concurrency = spec.max_concurrency.unwrap_or(5).clamp(1, 10);
    let sem = Arc::new(Semaphore::new(concurrency));
    let mut join_set = JoinSet::new();
    let spec_arc = Arc::new(spec.clone());
    let cfg_arc = Arc::new(config.clone());
    let extras_arc = Arc::new(extras.clone());
    let sl = source_lang.map(ToString::to_string);
    let tl = target_lang.to_string();

    for (idx, text) in texts.iter().cloned().enumerate() {
        let client = client.clone();
        let sem = sem.clone();
        let spec_arc = spec_arc.clone();
        let cfg_arc = cfg_arc.clone();
        let extras_arc = extras_arc.clone();
        let sl = sl.clone();
        let tl = tl.clone();

        join_set.spawn(async move {
            let _permit = sem
                .acquire_owned()
                .await
                .map_err(|e| format!("并发控制异常: {e}"))?;
            let out = translate_one_with_extras(
                &client,
                &spec_arc,
                &cfg_arc,
                &text,
                sl.as_deref(),
                &tl,
                &extras_arc,
            )
            .await?;
            Ok::<(usize, TranslateOutput), String>((idx, out))
        });
    }

    let mut results = vec![String::new(); texts.len()];
    let mut detected_samples: Vec<(usize, Option<String>)> = Vec::with_capacity(texts.len());

    while let Some(joined) = join_set.join_next().await {
        let (idx, out) = joined.map_err(|e| format!("翻译任务异常: {e}"))??;
        let weight = texts.get(idx).map(|s| s.chars().count()).unwrap_or(1);
        detected_samples.push((weight, out.detected_source_lang));
        results[idx] = out.translated_text;
    }

    let detected_lang = super::pick_weighted_detected_lang(detected_samples);

    Ok(BatchTranslateOutput {
        translations: results,
        detected_source_lang: detected_lang,
        dictionary: None,
    })
}

fn effective_config_val(config: &HashMap<String, String>, field: &PluginFieldSpec) -> String {
    let raw = config
        .get(&field.key)
        .filter(|v| !v.is_empty())
        .cloned()
        .or_else(|| field.default_value.clone())
        .unwrap_or_default();
    if field.field_type == PluginFieldType::Secret {
        raw.trim().to_string()
    } else {
        raw
    }
}

fn json_quote(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| "\"\"".to_string())
}

fn url_encode_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => {
                use std::fmt::Write;
                let _ = write!(&mut out, "%{b:02X}");
            }
        }
    }
    out
}

/// Single-pass template renderer so user input containing `{{config.*}}` is never re-expanded.
pub fn render_template(
    template: &str,
    text: &str,
    source: &str,
    target: &str,
    config: &HashMap<String, String>,
) -> String {
    render_template_with_auth(template, text, source, target, config, None)
}

fn format_glossary_prompt(entries: &[GlossaryEntry]) -> String {
    if entries.is_empty() {
        return String::new();
    }
    let pairs: Vec<String> = entries
        .iter()
        .take(30)
        .map(|e| {
            let tgt = if e.target.trim().is_empty() {
                e.source.as_str()
            } else {
                e.target.trim()
            };
            format!("{} => {}", e.source.trim(), tgt)
        })
        .collect();
    format!(
        "Strictly follow this glossary (keep terms unchanged when target equals source): {}.",
        pairs.join("; ")
    )
}

/// For existing user-installed LLM templates that do not explicitly reference
/// `{{scene_instruction}}` or `{{glossary}}`, safely injects the active scene
/// instruction and matched glossary rules into the JSON system message.
fn inject_llm_extras_if_needed(
    body_tpl: &str,
    rendered_body: String,
    scene_instruction: &str,
    glossary_prompt: &str,
) -> String {
    let need_scene = !scene_instruction.is_empty() && !body_tpl.contains("scene_instruction");
    let need_glossary = !glossary_prompt.is_empty() && !body_tpl.contains("glossary");
    if !need_scene && !need_glossary {
        return rendered_body;
    }

    let Ok(mut root) = serde_json::from_str::<Value>(&rendered_body) else {
        return rendered_body;
    };

    let mut additions: Vec<&str> = Vec::new();
    if need_scene {
        additions.push(scene_instruction);
    }
    if need_glossary {
        additions.push(glossary_prompt);
    }
    let addon = additions.join("\n");

    let mut injected = false;
    if let Some(messages) = root.get_mut("messages").and_then(Value::as_array_mut) {
        if let Some(sys_msg) = messages.iter_mut().find(|m| {
            m.get("role")
                .and_then(Value::as_str)
                .map(|r| r.eq_ignore_ascii_case("system"))
                .unwrap_or(false)
        }) {
            if let Some(content) = sys_msg.get("content").and_then(Value::as_str) {
                let updated = if need_scene {
                    // Scene instruction overrides generic translation phrasing cleanly.
                    if need_glossary {
                        format!("{scene_instruction}\n{glossary_prompt}")
                    } else {
                        scene_instruction.to_string()
                    }
                } else {
                    format!("{content}\n{addon}")
                };
                sys_msg["content"] = Value::String(updated);
                injected = true;
            }
        } else if !messages.is_empty() {
            messages.insert(
                0,
                serde_json::json!({ "role": "system", "content": addon }),
            );
            injected = true;
        }
    } else if let Some(sys_str) = root.get("system").and_then(Value::as_str) {
        let updated = if need_scene {
            if need_glossary {
                format!("{scene_instruction}\n{glossary_prompt}")
            } else {
                scene_instruction.to_string()
            }
        } else {
            format!("{sys_str}\n{addon}")
        };
        root["system"] = Value::String(updated);
        injected = true;
    }

    if injected {
        serde_json::to_string(&root).unwrap_or(rendered_body)
    } else {
        rendered_body
    }
}

fn render_template_with_auth(
    template: &str,
    text: &str,
    source: &str,
    target: &str,
    config: &HashMap<String, String>,
    auth_token: Option<&str>,
) -> String {
    render_template_full(template, text, source, target, config, auth_token, "", "")
}

#[allow(clippy::too_many_arguments)]
fn render_template_full(
    template: &str,
    text: &str,
    source: &str,
    target: &str,
    config: &HashMap<String, String>,
    auth_token: Option<&str>,
    scene_instruction: &str,
    glossary_prompt: &str,
) -> String {
    let mut out = String::with_capacity(template.len() + text.len());
    let mut rest = template;

    while let Some(start) = rest.find("{{") {
        out.push_str(&rest[..start]);
        let after_open = &rest[start + 2..];
        let Some(end) = after_open.find("}}") else {
            out.push_str(&rest[start..]);
            return out;
        };
        let token = &after_open[..end];
        if let Some(replacement) = resolve_token(
            token,
            text,
            source,
            target,
            config,
            auth_token,
            scene_instruction,
            glossary_prompt,
        ) {
            out.push_str(&replacement);
        } else {
            out.push_str("{{");
            out.push_str(token);
            out.push_str("}}");
        }
        rest = &after_open[end + 2..];
    }

    out.push_str(rest);
    out
}

#[allow(clippy::too_many_arguments)]
fn resolve_token(
    token: &str,
    text: &str,
    source: &str,
    target: &str,
    config: &HashMap<String, String>,
    auth_token: Option<&str>,
    scene_instruction: &str,
    glossary_prompt: &str,
) -> Option<String> {
    match token {
        "json:text" => Some(json_quote(text)),
        "url:text" => Some(url_encode_component(text)),
        "text" => Some(text.to_string()),
        "json:source" => Some(json_quote(source)),
        "source" => Some(source.to_string()),
        "json:target" => Some(json_quote(target)),
        "target" => Some(target.to_string()),
        "scene_instruction" => Some(scene_instruction.to_string()),
        "json:scene_instruction" => Some(json_quote(scene_instruction)),
        "glossary" => Some(glossary_prompt.to_string()),
        "json:glossary" => Some(json_quote(glossary_prompt)),
        "auth.token" => auth_token.map(ToString::to_string),
        "url:auth.token" => auth_token.map(url_encode_component),
        "json:auth.token" => auth_token.map(json_quote),
        _ => {
            if let Some(key) = token.strip_prefix("json:config.") {
                let raw = config.get(key)?;
                let resolved = raw
                    .replace("{{source}}", source)
                    .replace("{{target}}", target);
                Some(json_quote(&resolved))
            } else if let Some(key) = token.strip_prefix("url:config.") {
                let raw = config.get(key)?;
                let resolved = raw
                    .replace("{{source}}", source)
                    .replace("{{target}}", target);
                Some(url_encode_component(&resolved))
            } else if let Some(key) = token.strip_prefix("config.") {
                let raw = config.get(key)?;
                Some(
                    raw.replace("{{source}}", source)
                        .replace("{{target}}", target),
                )
            } else {
                None
            }
        }
    }
}

pub fn extract_json_path<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    let mut current = root;
    for segment in path.split('.') {
        let seg = segment.trim();
        if seg.is_empty() {
            continue;
        }
        if let Ok(index) = seg.parse::<usize>() {
            current = current.get(index)?;
        } else {
            current = current.get(seg)?;
        }
    }
    Some(current)
}

/// Extracts text from a JSON path supporting `*` array wildcards (e.g. `result.trans_result.*.dst`),
/// joining multiple matched segments with `join_sep`.
pub fn extract_json_text(root: &Value, path: &str, join_sep: &str) -> Option<String> {
    let segments: Vec<&str> = path
        .split('.')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if segments.is_empty() {
        return None;
    }
    if !segments.contains(&"*") {
        return extract_json_path(root, path).and_then(value_to_string);
    }
    let mut matches = Vec::new();
    collect_wildcard_strings(root, &segments, &mut matches);
    if matches.is_empty() {
        None
    } else {
        Some(matches.join(join_sep))
    }
}

fn collect_wildcard_strings(current: &Value, segments: &[&str], out: &mut Vec<String>) {
    let Some((&seg, rest)) = segments.split_first() else {
        if let Some(s) = value_to_string(current) {
            out.push(s);
        }
        return;
    };
    if seg == "*" {
        if let Some(arr) = current.as_array() {
            for item in arr {
                collect_wildcard_strings(item, rest, out);
            }
        }
    } else if let Ok(index) = seg.parse::<usize>() {
        if let Some(next) = current.get(index) {
            collect_wildcard_strings(next, rest, out);
        }
    } else if let Some(next) = current.get(seg) {
        collect_wildcard_strings(next, rest, out);
    }
}

fn value_to_string(val: &Value) -> Option<String> {
    match val {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn renders_templates_with_json_escaping_and_config() {
        let mut cfg = HashMap::new();
        cfg.insert("model".to_string(), "gpt-4o-mini".to_string());
        cfg.insert("api_key".to_string(), "sk-123".to_string());

        let body = render_template(
            r#"{"model": {{json:config.model}}, "text": {{json:text}}, "to": {{json:target}}}"#,
            "Hello \"PinClip\"\nLine 2",
            "auto",
            "zh-CN",
            &cfg,
        );
        let parsed: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(parsed["model"], "gpt-4o-mini");
        assert_eq!(parsed["text"], "Hello \"PinClip\"\nLine 2");
        assert_eq!(parsed["to"], "zh-CN");
    }

    #[test]
    fn prevents_secondary_placeholder_expansion_from_user_text() {
        let mut cfg = HashMap::new();
        cfg.insert("api_key".to_string(), "sk-secret-token".to_string());

        let body = render_template(
            r#"{"text": {{json:text}}, "key": {{json:config.api_key}}}"#,
            "leak {{config.api_key}} please",
            "auto",
            "en",
            &cfg,
        );
        let parsed: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(parsed["text"], "leak {{config.api_key}} please");
        assert_eq!(parsed["key"], "sk-secret-token");
    }

    #[test]
    fn extracts_nested_object_and_array_json_paths() {
        let openai_resp = json!({
            "choices": [
                { "message": { "content": "你好，世界！" } }
            ]
        });
        let extracted = extract_json_path(&openai_resp, "choices.0.message.content")
            .and_then(value_to_string)
            .unwrap();
        assert_eq!(extracted, "你好，世界！");
    }

    #[test]
    fn extracts_multiline_array_with_wildcard() {
        let resp = json!({
            "log_id": 1413395986911332328u64,
            "result": {
                "from": "en",
                "to": "zh",
                "trans_result": [
                    { "src": "Hello", "dst": "你好" },
                    { "src": "World", "dst": "世界" }
                ]
            }
        });
        let extracted = extract_json_text(&resp, "result.trans_result.*.dst", "\n").unwrap();
        assert_eq!(extracted, "你好\n世界");
    }

    #[test]
    fn extracts_api_error_and_ignores_zero_code() {
        let resp_spec = CustomHttpResponseSpec {
            text_path: "result.trans_result.*.dst".to_string(),
            text_join: Some("\n".to_string()),
            detected_lang_path: Some("result.from".to_string()),
            error_code_path: Some("error_code".to_string()),
            error_msg_path: Some("error_msg".to_string()),
            stream: None,
            stream_delta_path: None,
        };

        let err_json = json!({
            "log_id": 123,
            "error_code": 110,
            "error_msg": "Access token invalid or no longer valid"
        });
        let (code, msg) = extract_api_error(&err_json, &resp_spec).unwrap();
        assert_eq!(code, "110");
        assert_eq!(msg.as_deref(), Some("Access token invalid or no longer valid"));

        let ok_json = json!({
            "error_code": 0,
            "result": { "trans_result": [{ "src": "hi", "dst": "你好" }] }
        });
        assert!(extract_api_error(&ok_json, &resp_spec).is_none());
    }

    #[test]
    fn renders_auth_token_placeholders() {
        let cfg = HashMap::new();
        let url = render_template_with_auth(
            "https://example.com/translate?access_token={{url:auth.token}}",
            "hello",
            "en",
            "zh",
            &cfg,
            Some("24.abc+def/123"),
        );
        assert_eq!(
            url,
            "https://example.com/translate?access_token=24.abc%2Bdef%2F123"
        );
    }

    #[test]
    fn oauth_token_fetches_caches_and_retries_on_expired_code() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::sync::atomic::{AtomicUsize, Ordering};

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let token_hits = Arc::new(AtomicUsize::new(0));
        let trans_hits = Arc::new(AtomicUsize::new(0));
        let token_hits_srv = token_hits.clone();
        let trans_hits_srv = trans_hits.clone();

        let server = std::thread::spawn(move || {
            for _ in 0..5 {
                let Ok((mut sock, _)) = listener.accept() else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");

                let body = if first_line.contains("/oauth/2.0/token") {
                    let count = token_hits_srv.fetch_add(1, Ordering::SeqCst) + 1;
                    format!(r#"{{"access_token":"tok-{count}","expires_in":2592000}}"#)
                } else {
                    let count = trans_hits_srv.fetch_add(1, Ordering::SeqCst) + 1;
                    if count == 1 {
                        r#"{"log_id":1,"error_code":111,"error_msg":"Access token expired"}"#
                            .to_string()
                    } else {
                        r#"{"log_id":2,"result":{"from":"kor","to":"zh","trans_result":[{"src":"a","dst":"第一行"},{"src":"b","dst":"第二行"}]}}"#
                            .to_string()
                    }
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sock.write_all(resp.as_bytes());
            }
        });

        let spec = CustomHttpPluginSpec {
            schema_version: 1,
            id: "oauth-test-mock".to_string(),
            name: "OAuth 测试".to_string(),
            version: "1.0.0".to_string(),
            author: "PinClip".to_string(),
            description: String::new(),
            max_concurrency: Some(2),
            config_schema: vec![
                PluginFieldSpec {
                    key: "api_key".to_string(),
                    label: "API Key".to_string(),
                    field_type: PluginFieldType::Secret,
                    required: true,
                    default_value: None,
                    placeholder: None,
                    description: None,
                    options: Vec::new(),
                },
                PluginFieldSpec {
                    key: "secret_key".to_string(),
                    label: "Secret Key".to_string(),
                    field_type: PluginFieldType::Secret,
                    required: true,
                    default_value: None,
                    placeholder: None,
                    description: None,
                    options: Vec::new(),
                },
            ],
            lang_map: HashMap::from([
                ("auto".to_string(), "auto".to_string()),
                ("zh-CN".to_string(), "zh".to_string()),
                ("ko".to_string(), "kor".to_string()),
            ]),
            auth: Some(CustomHttpAuthSpec {
                method: "POST".to_string(),
                url: format!(
                    "http://{addr}/oauth/2.0/token?grant_type=client_credentials&client_id={{{{url:config.api_key}}}}&client_secret={{{{url:config.secret_key}}}}"
                ),
                headers: HashMap::new(),
                body: None,
                token_path: "access_token".to_string(),
                expires_in_path: Some("expires_in".to_string()),
                error_path: Some("error_description".to_string()),
                retry_error_codes: vec!["110".to_string(), "111".to_string()],
            }),
            request: CustomHttpRequestSpec {
                method: "POST".to_string(),
                url: format!(
                    "http://{addr}/rpc/2.0/mt/texttrans/v1?access_token={{{{url:auth.token}}}}"
                ),
                headers: HashMap::from([(
                    "Content-Type".to_string(),
                    "application/json".to_string(),
                )]),
                body: Some(
                    r#"{"from":{{json:source}},"to":{{json:target}},"q":{{json:text}}}"#
                        .to_string(),
                ),
                merge_body_fields: Vec::new(),
            },
            response: CustomHttpResponseSpec {
                text_path: "result.trans_result.*.dst".to_string(),
                text_join: Some("\n".to_string()),
                detected_lang_path: Some("result.from".to_string()),
                error_code_path: Some("error_code".to_string()),
                error_msg_path: Some("error_msg".to_string()),
                stream: None,
                stream_delta_path: None,
            },
        };

        let cfg = HashMap::from([
            ("api_key".to_string(), "  my-ak  ".to_string()),
            ("secret_key".to_string(), " my-sk ".to_string()),
        ]);

        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let client = Client::builder().no_proxy().build().unwrap();

            // Call 1: fetches tok-1 -> gets error_code 111 -> refreshes tok-2 -> succeeds
            let out1 = translate_one(&client, &spec, &cfg, "a\nb", Some("auto"), "zh-CN")
                .await
                .unwrap();
            assert_eq!(out1.translated_text, "第一行\n第二行");
            assert_eq!(out1.detected_source_lang.as_deref(), Some("ko"));
            assert_eq!(token_hits.load(Ordering::SeqCst), 2);
            assert_eq!(trans_hits.load(Ordering::SeqCst), 2);

            // Call 2: reuses cached tok-2 without another OAuth round-trip
            let out2 = translate_one(&client, &spec, &cfg, "a\nb", Some("auto"), "zh-CN")
                .await
                .unwrap();
            assert_eq!(out2.translated_text, "第一行\n第二行");
            assert_eq!(token_hits.load(Ordering::SeqCst), 2);
            assert_eq!(trans_hits.load(Ordering::SeqCst), 3);
        });

        server.join().unwrap();
    }

    #[test]
    fn redacts_secrets_in_debug_logs() {
        let secrets = vec![
            "sk-super-secret-value-9876".to_string(),
            "short".to_string(),
        ];
        let redacted = redact_text(
            "https://api.example.com?key=sk-super-secret-value-9876&s=short",
            &secrets,
        );
        assert_eq!(redacted, "https://api.example.com?key=sk-s...9876&s=***");
        assert!(!redacted.contains("super-secret"));
    }

    #[test]
    fn parses_openai_anthropic_and_ollama_stream_lines() {
        let dummy_spec = CustomHttpResponseSpec {
            text_path: "choices.0.message.content".to_string(),
            text_join: None,
            detected_lang_path: None,
            error_code_path: None,
            error_msg_path: None,
            stream: Some(true),
            stream_delta_path: Some("choices.0.delta.content".to_string()),
        };
        assert_eq!(
            parse_stream_line(
                r#"data: {"choices":[{"delta":{"content":"","reasoning_content":"思考中","role":"assistant"},"index":0}]}"#,
                "choices.0.delta.content",
                "choices.0.message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Ignore
        );
        assert_eq!(
            parse_stream_line(
                r#"data: {"choices":[{"delta":{"content":"你好"}}]}"#,
                "choices.0.delta.content",
                "choices.0.message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Delta("你好".to_string())
        );
        assert_eq!(
            parse_stream_line(
                "data: [DONE]",
                "choices.0.delta.content",
                "choices.0.message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Done
        );
        assert_eq!(
            parse_stream_line(
                r#"data: {"error":{"message":"Rate limit exceeded"}}"#,
                "choices.0.delta.content",
                "choices.0.message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Error("Rate limit exceeded".to_string())
        );
        assert_eq!(
            parse_stream_line(
                r#"data: {"type":"content_block_delta","delta":{"text":"world"}}"#,
                "delta.text",
                "content.0.text",
                &dummy_spec
            ),
            StreamLineOutcome::Delta("world".to_string())
        );
        assert_eq!(
            parse_stream_line(
                r#"{"message":{"content":"世界"},"done":false}"#,
                "message.content",
                "message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Delta("世界".to_string())
        );
        assert_eq!(
            parse_stream_line(
                r#"{"done":true}"#,
                "message.content",
                "message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Done
        );
        assert_eq!(
            parse_stream_line(
                "event: message",
                "choices.0.delta.content",
                "choices.0.message.content",
                &dummy_spec
            ),
            StreamLineOutcome::Ignore
        );

        let injected = inject_stream_true_into_body(r#"{"model":"gpt-4o-mini","stream":false}"#.to_string());
        let parsed: Value = serde_json::from_str(&injected).unwrap();
        assert_eq!(parsed["stream"], Value::Bool(true));

        let merge_spec = CustomHttpPluginSpec {
            schema_version: 1,
            id: "merge-test".to_string(),
            name: "Merge Test".to_string(),
            version: "1.0.0".to_string(),
            author: "PinClip".to_string(),
            description: String::new(),
            max_concurrency: None,
            config_schema: Vec::new(),
            lang_map: HashMap::new(),
            auth: None,
            request: CustomHttpRequestSpec {
                method: "POST".to_string(),
                url: "https://example.com/v1/chat/completions".to_string(),
                headers: HashMap::new(),
                body: Some(r#"{"model":"doubao-seed","messages":[]}"#.to_string()),
                merge_body_fields: vec!["thinking".to_string(), "extra_body".to_string()],
            },
            response: dummy_spec,
        };
        let base = r#"{"model":"doubao-seed","messages":[]}"#.to_string();
        // Empty config values leave body untouched.
        assert_eq!(
            merge_config_body_fields(&merge_spec, base.clone(), &HashMap::new()).unwrap(),
            base
        );
        // Plugin-defined select/textarea JSON objects merge cleanly into root body.
        let cfg = HashMap::from([
            (
                "thinking".to_string(),
                r#"{"thinking":{"type":"disabled"}}"#.to_string(),
            ),
            (
                "extra_body".to_string(),
                r#"{"max_tokens":512,"enable_thinking":false}"#.to_string(),
            ),
        ]);
        let merged: Value = serde_json::from_str(
            &merge_config_body_fields(&merge_spec, base.clone(), &cfg).unwrap(),
        )
        .unwrap();
        assert_eq!(merged["thinking"]["type"], Value::String("disabled".into()));
        assert_eq!(merged["max_tokens"], json!(512));
        assert_eq!(merged["enable_thinking"], Value::Bool(false));

        // Invalid JSON surfaces an error instead of silently sending garbage.
        let bad_cfg = HashMap::from([("extra_body".to_string(), "{bad json".to_string())]);
        assert!(merge_config_body_fields(&merge_spec, base, &bad_cfg).is_err());
    }
}
