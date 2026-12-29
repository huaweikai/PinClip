use std::collections::HashMap;

use serde_json::Value;

use super::CustomHttpPluginSpec;
use crate::translate::{GlossaryEntry, PluginFieldSpec, PluginFieldType};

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

/// Merges optional JSON-object config fields listed in `spec.request.merge_body_fields`
/// into the root JSON request body. Empty config values are skipped cleanly so strict APIs
/// never receive unknown keys; invalid JSON surfaces a clear error naming the field.
pub(super) fn merge_config_body_fields(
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
        if let Some(raw) = effective_cfg
            .get(k)
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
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

pub(super) fn inject_stream_true_into_body(rendered_body: String) -> String {
    let Ok(mut root) = serde_json::from_str::<Value>(&rendered_body) else {
        return rendered_body;
    };
    if let Some(obj) = root.as_object_mut() {
        obj.insert("stream".to_string(), Value::Bool(true));
        return serde_json::to_string(&root).unwrap_or(rendered_body);
    }
    rendered_body
}

pub(super) fn effective_config_val(
    config: &HashMap<String, String>,
    field: &PluginFieldSpec,
) -> String {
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

pub(super) fn url_encode_component(s: &str) -> String {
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

pub(super) fn format_glossary_prompt(entries: &[GlossaryEntry]) -> String {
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
pub(super) fn inject_llm_extras_if_needed(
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
            messages.insert(0, serde_json::json!({ "role": "system", "content": addon }));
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

pub(super) fn render_template_with_auth(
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
pub(super) fn render_template_full(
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
