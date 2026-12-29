mod auth;
mod debug_log;
mod response;
mod stream;
mod template;

#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Instant;

use reqwest::{Client, Method};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;

use super::{BatchTranslateOutput, PluginFieldSpec, TranslateExtras, TranslateOutput};
use auth::resolve_auth_token;
use debug_log::{collect_secret_values, record_debug_log};
use response::{extract_api_error, value_to_string};
use template::{
    effective_config_val, format_glossary_prompt, inject_llm_extras_if_needed,
    merge_config_body_fields, render_template_full,
};

pub use debug_log::{
    clear_debug_logs, debug_log_state, is_debug_logging_enabled, set_debug_logging_enabled,
    PluginDebugLogEntry, PluginDebugLogState,
};
pub use response::{extract_json_path, extract_json_text, supports_streaming};
pub use stream::translate_one_stream;
pub use template::{is_llm_spec, render_template, uses_glossary_token};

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
    translate_one_with_extras(
        client,
        spec,
        config,
        text,
        source_lang,
        target_lang,
        &extras,
    )
    .await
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
        Some(resolve_auth_token(client, spec, auth, &effective_cfg, false).await?)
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
            auth_token = Some(resolve_auth_token(client, spec, auth, &effective_cfg, true).await?);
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
    let scene_str = extras.scene.instruction(mapped_target).unwrap_or_default();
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
    let translated_text =
        match extract_json_text(&json, path, join_sep).map(|s| s.trim().to_string()) {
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

pub async fn translate_batch(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    texts: &[String],
    source_lang: Option<&str>,
    target_lang: &str,
) -> Result<BatchTranslateOutput, String> {
    let extras = TranslateExtras::default();
    translate_batch_with_extras(
        client,
        spec,
        config,
        texts,
        source_lang,
        target_lang,
        &extras,
    )
    .await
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
        let one = translate_one_with_extras(
            client,
            spec,
            config,
            &texts[0],
            source_lang,
            target_lang,
            extras,
        )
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
