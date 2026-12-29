use serde_json::Value;

use super::template::is_llm_spec;
use super::{CustomHttpPluginSpec, CustomHttpResponseSpec};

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

pub(super) fn effective_stream_delta_path(spec: &CustomHttpPluginSpec) -> &str {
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

#[derive(Debug, PartialEq, Eq)]
pub(super) enum StreamLineOutcome {
    Delta(String),
    Done,
    Error(String),
    Ignore,
}

pub(super) fn parse_stream_line(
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

pub(super) fn extract_api_error(
    json: &Value,
    resp_spec: &CustomHttpResponseSpec,
) -> Option<(String, Option<String>)> {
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

pub(super) fn value_to_string(val: &Value) -> Option<String> {
    match val {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}
