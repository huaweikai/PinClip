use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex as StdMutex, OnceLock};

use chrono::Utc;
use serde::{Deserialize, Serialize};

use super::template::url_encode_component;
use crate::translate::{PluginFieldSpec, PluginFieldType};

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

pub(super) fn collect_secret_values(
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
pub(super) fn record_debug_log(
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

#[cfg(test)]
mod tests {
    use super::*;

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
}
