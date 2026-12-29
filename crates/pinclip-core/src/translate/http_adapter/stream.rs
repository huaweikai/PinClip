use std::collections::HashMap;
use std::time::{Duration, Instant};

use reqwest::{Client, Method};
use serde_json::Value;

use super::auth::resolve_auth_token;
use super::debug_log::{collect_secret_values, is_debug_logging_enabled, record_debug_log};
use super::response::{
    effective_stream_delta_path, extract_api_error, extract_json_text, parse_stream_line,
    StreamLineOutcome,
};
use super::template::{
    effective_config_val, format_glossary_prompt, inject_llm_extras_if_needed,
    inject_stream_true_into_body, merge_config_body_fields, render_template_full,
};
use super::CustomHttpPluginSpec;
use crate::translate::{TranslateExtras, TranslateOutput};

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

    let scene_str = extras.scene.instruction(mapped_target).unwrap_or_default();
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
        return Err(format!(
            "插件请求地址必须以 http:// 或 https:// 开头: {url}"
        ));
    }

    let method_str = spec.request.method.trim().to_uppercase();
    let method =
        Method::from_bytes(method_str.as_bytes()).map_err(|e| format!("无效 HTTP 方法: {e}"))?;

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
        let translated =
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
