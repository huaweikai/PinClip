use std::collections::HashMap;
use std::sync::Arc;

use reqwest::{Client, Method};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;

use super::{BatchTranslateOutput, PluginFieldSpec, TranslateOutput};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CustomHttpRequestSpec {
    #[serde(default = "default_post")]
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: HashMap<String, String>,
    #[serde(default)]
    pub body: Option<String>,
}

fn default_post() -> String {
    "POST".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CustomHttpResponseSpec {
    #[serde(default)]
    pub text_path: String,
    #[serde(default)]
    pub detected_lang_path: Option<String>,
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
    pub config_schema: Vec<PluginFieldSpec>,
    #[serde(default)]
    pub lang_map: HashMap<String, String>,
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
        Ok(())
    }
}

pub async fn translate_one(
    client: &Client,
    spec: &CustomHttpPluginSpec,
    config: &HashMap<String, String>,
    text: &str,
    source_lang: Option<&str>,
    target_lang: &str,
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
    for field in &spec.config_schema {
        effective_cfg.insert(field.key.clone(), effective_config_val(config, field));
    }
    for (k, v) in config {
        effective_cfg.insert(k.clone(), v.clone());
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

    let url = render_template(
        &spec.request.url,
        text,
        mapped_source,
        mapped_target,
        &effective_cfg,
    );
    if !url.starts_with("http://") && !url.starts_with("https://") {
        return Err(format!(
            "插件请求地址必须以 http:// 或 https:// 开头: {url}"
        ));
    }

    let method = Method::from_bytes(spec.request.method.trim().to_uppercase().as_bytes())
        .map_err(|e| format!("无效 HTTP 方法: {e}"))?;

    let mut req_builder = client.request(method, &url);
    for (k, v) in &spec.request.headers {
        let rendered = render_template(v, text, mapped_source, mapped_target, &effective_cfg);
        if !rendered.trim().is_empty() {
            req_builder = req_builder.header(k, rendered);
        }
    }

    if let Some(body_tpl) = &spec.request.body {
        let body = render_template(body_tpl, text, mapped_source, mapped_target, &effective_cfg);
        req_builder = req_builder.body(body);
    }

    let resp = req_builder
        .send()
        .await
        .map_err(|e| format!("插件「{}」网络请求失败: {e}", spec.name))?;

    let status = resp.status();
    let raw_body = resp
        .text()
        .await
        .map_err(|e| format!("读取插件「{}」响应失败: {e}", spec.name))?;

    if !status.is_success() {
        let snippet: String = raw_body.chars().take(240).collect();
        return Err(format!(
            "插件「{}」返回 HTTP {status}: {snippet}",
            spec.name
        ));
    }

    let path = spec.response.text_path.trim();
    if path.is_empty() {
        return Ok(TranslateOutput {
            translated_text: raw_body.trim().to_string(),
            detected_source_lang: None,
        });
    }

    let json: Value = serde_json::from_str(&raw_body)
        .map_err(|e| format!("插件「{}」响应不是有效 JSON: {e}", spec.name))?;

    let translated_text = extract_json_path(&json, path)
        .and_then(value_to_string)
        .map(|s| s.trim().to_string())
        .ok_or_else(|| format!("插件「{}」未能按路径 \"{path}\" 提取译文", spec.name))?;

    let detected_source_lang = spec
        .response
        .detected_lang_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .and_then(|p| extract_json_path(&json, p))
        .and_then(value_to_string);

    Ok(TranslateOutput {
        translated_text,
        detected_source_lang,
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
    if texts.is_empty() {
        return Ok(BatchTranslateOutput {
            translations: Vec::new(),
            detected_source_lang: None,
        });
    }

    if texts.len() == 1 {
        let one = translate_one(client, spec, config, &texts[0], source_lang, target_lang).await?;
        return Ok(BatchTranslateOutput {
            translations: vec![one.translated_text],
            detected_source_lang: one.detected_source_lang,
        });
    }

    let sem = Arc::new(Semaphore::new(5));
    let mut join_set = JoinSet::new();
    let spec_arc = Arc::new(spec.clone());
    let cfg_arc = Arc::new(config.clone());
    let sl = source_lang.map(ToString::to_string);
    let tl = target_lang.to_string();

    for (idx, text) in texts.iter().cloned().enumerate() {
        let client = client.clone();
        let sem = sem.clone();
        let spec_arc = spec_arc.clone();
        let cfg_arc = cfg_arc.clone();
        let sl = sl.clone();
        let tl = tl.clone();

        join_set.spawn(async move {
            let _permit = sem
                .acquire_owned()
                .await
                .map_err(|e| format!("并发控制异常: {e}"))?;
            let out =
                translate_one(&client, &spec_arc, &cfg_arc, &text, sl.as_deref(), &tl).await?;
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
    })
}

fn effective_config_val(config: &HashMap<String, String>, field: &PluginFieldSpec) -> String {
    config
        .get(&field.key)
        .filter(|v| !v.is_empty())
        .cloned()
        .or_else(|| field.default_value.clone())
        .unwrap_or_default()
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
        if let Some(replacement) = resolve_token(token, text, source, target, config) {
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

fn resolve_token(
    token: &str,
    text: &str,
    source: &str,
    target: &str,
    config: &HashMap<String, String>,
) -> Option<String> {
    match token {
        "json:text" => Some(json_quote(text)),
        "url:text" => Some(url_encode_component(text)),
        "text" => Some(text.to_string()),
        "json:source" => Some(json_quote(source)),
        "source" => Some(source.to_string()),
        "json:target" => Some(json_quote(target)),
        "target" => Some(target.to_string()),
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
}
