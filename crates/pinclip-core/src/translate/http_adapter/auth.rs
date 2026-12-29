use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use reqwest::{Client, Method};
use serde_json::Value;
use sha2::{Digest, Sha256};
use tokio::sync::Mutex as AsyncMutex;

use super::debug_log::{collect_secret_values, is_debug_logging_enabled, record_debug_log};
use super::response::{extract_json_path, value_to_string};
use super::template::render_template_with_auth;
use super::{CustomHttpAuthSpec, CustomHttpPluginSpec};

struct CachedAuthToken {
    token: String,
    expires_at: Instant,
}

static AUTH_TOKEN_CACHE: OnceLock<AsyncMutex<HashMap<String, CachedAuthToken>>> = OnceLock::new();

fn auth_token_cache() -> &'static AsyncMutex<HashMap<String, CachedAuthToken>> {
    AUTH_TOKEN_CACHE.get_or_init(|| AsyncMutex::new(HashMap::new()))
}

pub(super) async fn resolve_auth_token(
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
    if let Some(path) = auth
        .error_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
    {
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
