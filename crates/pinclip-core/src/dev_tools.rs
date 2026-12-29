use base64::engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD};
use base64::Engine;
use chrono::{DateTime, Datelike, Duration, Local, NaiveDate, NaiveDateTime, TimeZone, Timelike, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// A detected structured insight displayed in Quick Preview for developer ergonomics.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DevInsight {
    /// Semantic kind: "jwt", "timestamp", "datetime", "json_escaped", "url_query", "url_decoded", "base64"
    pub kind: String,
    /// Optional status badge: "valid", "expired", "info"
    pub status: Option<String>,
    /// Label key for localized UI display
    pub label_key: String,
    /// Human-readable summary value
    pub value: String,
}

/// An applicable one-click text transformation.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DevTransform {
    /// Stable identifier (also maps to i18n label key `dev_tf_<id>`)
    pub id: String,
    /// Transformed output text
    pub output: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DevInspectResult {
    pub insights: Vec<DevInsight>,
    pub transforms: Vec<DevTransform>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct IdentifierVariant {
    /// "camel", "snake", "pascal", "kebab", "upper_snake"
    pub style: String,
    pub value: String,
}

/// Inspects a clipboard text snippet offline and returns detected developer insights
/// plus all applicable one-click transforms.
pub fn inspect_text(raw: &str) -> DevInspectResult {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return DevInspectResult {
            insights: Vec::new(),
            transforms: Vec::new(),
        };
    }

    let mut insights = Vec::new();
    let mut transforms = Vec::new();

    // 1. JWT detection (before generic Base64 so JWT isn't misread)
    let is_jwt = try_inspect_jwt(trimmed, &mut insights, &mut transforms);

    // 1b. cURL command inspection & redaction (before URL / JSON / Base64)
    let is_curl = if !is_jwt {
        try_inspect_curl(trimmed, &mut insights, &mut transforms)
    } else {
        false
    };

    // 1c. Cron expression schedule (5-field Unix or 6-field Quartz/Spring)
    let is_cron = if !is_jwt && !is_curl {
        try_inspect_cron(trimmed, &mut insights, &mut transforms)
    } else {
        false
    };

    // 2. Unix timestamp (10s / 13ms)
    let is_timestamp = if !is_jwt && !is_curl && !is_cron {
        try_inspect_timestamp(trimmed, &mut insights, &mut transforms)
    } else {
        false
    };

    // 3. Datetime -> Unix timestamp
    if !is_jwt && !is_curl && !is_cron && !is_timestamp {
        try_inspect_datetime(trimmed, &mut insights, &mut transforms);
    }

    // 4. JSON (object/array or escaped JSON string)
    let is_json = if !is_jwt && !is_curl && !is_cron && !is_timestamp {
        try_inspect_json(trimmed, &mut insights, &mut transforms)
    } else {
        false
    };

    // 5. URL query parsing & percent decode/encode
    if !is_jwt && !is_curl && !is_cron && !is_timestamp {
        try_inspect_url(trimmed, &mut insights, &mut transforms);
    }

    // 6. Base64 decode (only if not JWT/cURL/Cron/timestamp/JSON)
    if !is_jwt && !is_curl && !is_cron && !is_timestamp && !is_json {
        try_inspect_base64_decode(trimmed, &mut insights, &mut transforms);
    }

    // 7. Secret / PII redaction (only emitted when patterns actually match)
    if !is_curl {
        if let Some(redacted) = redact_secrets(raw) {
            if redacted != raw {
                transforms.push(DevTransform {
                    id: "redact_secrets".to_string(),
                    output: redacted,
                });
            }
        }
    }

    // 8. Identifier case conversion for short single-line phrases / identifiers
    if !is_jwt
        && !is_curl
        && !is_cron
        && !is_timestamp
        && !is_json
        && !trimmed.starts_with("http://")
        && !trimmed.starts_with("https://")
    {
        let variants = generate_identifier_cases(trimmed);
        if variants.len() >= 2 {
            for v in variants {
                if v.value != trimmed {
                    transforms.push(DevTransform {
                        id: format!("case_{}", v.style),
                        output: v.value,
                    });
                }
            }
        }
    }

    // 9. Single-line whitespace normalization (useful for terminal logs / wrapped commands)
    if !is_json && !is_cron {
        if let Some(compact) = collapse_to_single_line(raw) {
            if compact != raw && compact != trimmed {
                transforms.push(DevTransform {
                    id: "single_line".to_string(),
                    output: compact,
                });
            }
        }
    }

    // 10. Generic Base64 encode (for reasonably sized text, placed at tail)
    if !is_jwt && !is_cron && trimmed.len() <= 16_384 {
        let encoded = STANDARD.encode(raw.as_bytes());
        if encoded != trimmed {
            transforms.push(DevTransform {
                id: "base64_encode".to_string(),
                output: encoded,
            });
        }
    }

    DevInspectResult {
        insights,
        transforms,
    }
}

/// Generates code identifier naming variants from a concise English phrase or identifier.
/// Returns an empty list when input is too long, multi-line, or contains non-Latin scripts.
pub fn generate_identifier_cases(raw: &str) -> Vec<IdentifierVariant> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 72 || trimmed.contains('\n') || trimmed.contains('\r') {
        return Vec::new();
    }

    // Only ASCII letters, digits, and common word separators / light punctuation.
    if !trimmed.chars().all(|c| {
        c.is_ascii_alphanumeric()
            || matches!(
                c,
                ' ' | '\t' | '_' | '-' | '.' | '/' | '\'' | ',' | ':' | '(' | ')'
            )
    }) {
        return Vec::new();
    }

    // Reject URLs or file paths with protocol.
    if trimmed.contains("://") {
        return Vec::new();
    }

    let words = split_identifier_words(trimmed);
    if words.is_empty() || words.len() > 8 {
        return Vec::new();
    }
    if !words.iter().any(|w| w.chars().any(|c| c.is_ascii_alphabetic())) {
        return Vec::new();
    }
    // Single 1-char token isn't useful as a code identifier suggestion.
    if words.len() == 1 && words[0].len() < 2 {
        return Vec::new();
    }

    let camel = to_camel_case(&words);
    let snake = words.join("_");
    let pascal = to_pascal_case(&words);
    let kebab = words.join("-");
    let upper_snake = words
        .iter()
        .map(|w| w.to_ascii_uppercase())
        .collect::<Vec<_>>()
        .join("_");

    let candidates = [
        ("camel", camel),
        ("snake", snake),
        ("pascal", pascal),
        ("kebab", kebab),
        ("upper_snake", upper_snake),
    ];

    let mut out = Vec::with_capacity(5);
    let mut seen = Vec::with_capacity(5);
    for (style, value) in candidates {
        if value.is_empty() {
            continue;
        }
        // When there's only 1 word, deduplicate identical representations (camel == snake == kebab).
        if words.len() == 1 && seen.iter().any(|s| s == &value) {
            continue;
        }
        seen.push(value.clone());
        out.push(IdentifierVariant {
            style: style.to_string(),
            value,
        });
    }
    out
}

fn split_identifier_words(input: &str) -> Vec<String> {
    // Strip trailing possessive "'s" or "'S" before splitting
    let cleaned = input.replace("'s", "").replace("'S", "");
    let mut raw_tokens: Vec<String> = Vec::new();
    let mut current = String::new();

    for ch in cleaned.chars() {
        if ch.is_ascii_alphanumeric() {
            current.push(ch);
        } else if !current.is_empty() {
            raw_tokens.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        raw_tokens.push(current);
    }

    // Split camelCase / PascalCase / acronym boundaries (e.g. HTTPServer -> http, server)
    let mut words = Vec::new();
    for token in raw_tokens {
        let chars: Vec<char> = token.chars().collect();
        let mut word = String::new();
        for i in 0..chars.len() {
            let c = chars[i];
            if i > 0 {
                let prev = chars[i - 1];
                let next_is_lower = chars.get(i + 1).is_some_and(|n| n.is_ascii_lowercase());
                let split_here = (prev.is_ascii_lowercase() && c.is_ascii_uppercase())
                    || (prev.is_ascii_uppercase() && c.is_ascii_uppercase() && next_is_lower)
                    || (prev.is_ascii_digit() && c.is_ascii_uppercase());
                if split_here && !word.is_empty() {
                    words.push(word.to_ascii_lowercase());
                    word.clear();
                }
            }
            word.push(c);
        }
        if !word.is_empty() {
            words.push(word.to_ascii_lowercase());
        }
    }
    words
}

fn capitalize_ascii(word: &str) -> String {
    let mut chars = word.chars();
    match chars.next() {
        Some(first) => {
            let mut s = String::with_capacity(word.len());
            s.push(first.to_ascii_uppercase());
            s.push_str(chars.as_str());
            s
        }
        None => String::new(),
    }
}

fn to_camel_case(words: &[String]) -> String {
    let mut out = String::new();
    for (i, w) in words.iter().enumerate() {
        if i == 0 {
            out.push_str(w);
        } else {
            out.push_str(&capitalize_ascii(w));
        }
    }
    out
}

fn to_pascal_case(words: &[String]) -> String {
    let mut out = String::new();
    for w in words {
        out.push_str(&capitalize_ascii(w));
    }
    out
}

// MARK: - 1. JWT

fn try_inspect_jwt(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) -> bool {
    if trimmed.contains(char::is_whitespace) || trimmed.len() < 20 {
        return false;
    }
    let parts: Vec<&str> = trimmed.split('.').collect();
    if parts.len() != 3 || parts.iter().any(|p| p.is_empty()) {
        return false;
    }
    if !parts
        .iter()
        .all(|p| p.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'='))
    {
        return false;
    }

    let Some(header_bytes) = decode_b64url(parts[0]) else {
        return false;
    };
    let Some(payload_bytes) = decode_b64url(parts[1]) else {
        return false;
    };

    let Ok(header_val) = serde_json::from_slice::<Value>(&header_bytes) else {
        return false;
    };
    let Ok(payload_val) = serde_json::from_slice::<Value>(&payload_bytes) else {
        return false;
    };

    let Some(header_obj) = header_val.as_object() else {
        return false;
    };
    let Some(payload_obj) = payload_val.as_object() else {
        return false;
    };
    if !header_obj.contains_key("alg") && !header_obj.contains_key("typ") {
        return false;
    }

    let mut summary_parts = Vec::new();
    if let Some(alg) = header_obj.get("alg").and_then(|v| v.as_str()) {
        summary_parts.push(format!("alg={alg}"));
    }
    if let Some(sub) = payload_obj.get("sub").and_then(|v| v.as_str()) {
        summary_parts.push(format!("sub={}", truncate_chars(sub, 24)));
    }

    let mut status = Some("info".to_string());
    if let Some(exp) = payload_obj.get("exp").and_then(|v| v.as_i64()) {
        if let Some(dt_utc) = Utc.timestamp_opt(exp, 0).single() {
            let local_str = dt_utc
                .with_timezone(&Local)
                .format("%Y-%m-%d %H:%M:%S")
                .to_string();
            let expired = exp < Utc::now().timestamp();
            status = Some(if expired { "expired" } else { "valid" }.to_string());
            summary_parts.push(format!("exp {local_str}"));
        }
    }

    let combined = serde_json::json!({
        "header": header_val,
        "payload": payload_val,
    });
    if let Ok(pretty) = serde_json::to_string_pretty(&combined) {
        insights.push(DevInsight {
            kind: "jwt".to_string(),
            status,
            label_key: "jwt".to_string(),
            value: summary_parts.join(" · "),
        });
        transforms.push(DevTransform {
            id: "jwt_decode".to_string(),
            output: pretty,
        });
    }
    true
}

fn decode_b64url(s: &str) -> Option<Vec<u8>> {
    let stripped = s.trim_end_matches('=');
    URL_SAFE_NO_PAD
        .decode(stripped)
        .or_else(|_| URL_SAFE.decode(s))
        .ok()
}

// MARK: - 2. Unix Timestamp

fn try_inspect_timestamp(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) -> bool {
    if !(trimmed.len() == 10 || trimmed.len() == 13) || !trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let Ok(val) = trimmed.parse::<i64>() else {
        return false;
    };

    // Reasonable epoch bounds: 2001-09-09 ..= 2100-01-01
    let (dt_utc, is_ms) = if trimmed.len() == 10 {
        if !(1_000_000_000..=4_102_444_800).contains(&val) {
            return false;
        }
        match Utc.timestamp_opt(val, 0).single() {
            Some(dt) => (dt, false),
            None => return false,
        }
    } else {
        if !(1_000_000_000_000..=4_102_444_800_000).contains(&val) {
            return false;
        }
        match Utc.timestamp_millis_opt(val).single() {
            Some(dt) => (dt, true),
            None => return false,
        }
    };

    let local_dt = dt_utc.with_timezone(&Local);
    let (local_str, utc_str) = if is_ms {
        (
            local_dt.format("%Y-%m-%d %H:%M:%S%.3f").to_string(),
            dt_utc.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string(),
        )
    } else {
        (
            local_dt.format("%Y-%m-%d %H:%M:%S").to_string(),
            dt_utc.format("%Y-%m-%dT%H:%M:%SZ").to_string(),
        )
    };

    insights.push(DevInsight {
        kind: "timestamp".to_string(),
        status: Some("info".to_string()),
        label_key: "timestamp".to_string(),
        value: format!("{local_str}  (UTC {utc_str})"),
    });
    transforms.push(DevTransform {
        id: "timestamp_local".to_string(),
        output: local_str,
    });
    transforms.push(DevTransform {
        id: "timestamp_utc".to_string(),
        output: utc_str,
    });
    true
}

// MARK: - 3. Datetime -> Unix Timestamp

fn try_inspect_datetime(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) -> bool {
    if trimmed.len() < 10 || trimmed.len() > 40 || trimmed.contains('\n') {
        return false;
    }

    let parsed_utc: Option<DateTime<Utc>> = DateTime::parse_from_rfc3339(trimmed)
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
        .or_else(|| {
            const FORMATS: &[&str] = &[
                "%Y-%m-%d %H:%M:%S",
                "%Y-%m-%d %H:%M:%S%.f",
                "%Y-%m-%dT%H:%M:%S",
                "%Y-%m-%dT%H:%M:%S%.f",
                "%Y/%m/%d %H:%M:%S",
            ];
            for fmt in FORMATS {
                if let Ok(naive) = NaiveDateTime::parse_from_str(trimmed, fmt) {
                    if let Some(local_dt) = Local.from_local_datetime(&naive).earliest() {
                        return Some(local_dt.with_timezone(&Utc));
                    }
                }
            }
            if let Ok(date) = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d")
                .or_else(|_| NaiveDate::parse_from_str(trimmed, "%Y/%m/%d"))
            {
                if let Some(naive) = date.and_hms_opt(0, 0, 0) {
                    if let Some(local_dt) = Local.from_local_datetime(&naive).earliest() {
                        return Some(local_dt.with_timezone(&Utc));
                    }
                }
            }
            None
        });

    let Some(dt_utc) = parsed_utc else {
        return false;
    };

    let secs = dt_utc.timestamp();
    let millis = dt_utc.timestamp_millis();
    insights.push(DevInsight {
        kind: "datetime".to_string(),
        status: Some("info".to_string()),
        label_key: "datetime".to_string(),
        value: format!("{secs} s · {millis} ms"),
    });
    transforms.push(DevTransform {
        id: "datetime_unix_s".to_string(),
        output: secs.to_string(),
    });
    transforms.push(DevTransform {
        id: "datetime_unix_ms".to_string(),
        output: millis.to_string(),
    });
    true
}

// MARK: - 4. JSON

fn try_inspect_json(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) -> bool {
    // Case A: Direct JSON object or array
    if (trimmed.starts_with('{') && trimmed.ends_with('}'))
        || (trimmed.starts_with('[') && trimmed.ends_with(']'))
    {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            if let Ok(pretty) = serde_json::to_string_pretty(&val) {
                if pretty != trimmed {
                    transforms.push(DevTransform {
                        id: "json_pretty".to_string(),
                        output: pretty,
                    });
                }
            }
            if let Ok(minified) = serde_json::to_string(&val) {
                if minified != trimmed {
                    transforms.push(DevTransform {
                        id: "json_minify".to_string(),
                        output: minified,
                    });
                }
            }
            return true;
        }
    }

    // Case B1: JSON-encoded string containing JSON, e.g. "{\"a\":1}"
    if trimmed.starts_with('"') && trimmed.ends_with('"') && trimmed.len() >= 4 {
        if let Ok(Value::String(inner)) = serde_json::from_str::<Value>(trimmed) {
            if let Some(pretty) = parse_structured_json_pretty(inner.trim()) {
                insights.push(DevInsight {
                    kind: "json_escaped".to_string(),
                    status: Some("info".to_string()),
                    label_key: "json_escaped".to_string(),
                    value: truncate_chars(&pretty.replace('\n', " "), 96),
                });
                transforms.push(DevTransform {
                    id: "json_unescape".to_string(),
                    output: pretty,
                });
                return true;
            }
        }
    }

    // Case B2: Raw unquoted escaped JSON from logs, e.g. {\"a\":1,\"b\":\"ok\"}
    if trimmed.contains("\\\"")
        && ((trimmed.starts_with('{') && trimmed.ends_with('}'))
            || (trimmed.starts_with('[') && trimmed.ends_with(']')))
    {
        let wrapped = format!("\"{trimmed}\"");
        if let Ok(Value::String(inner)) = serde_json::from_str::<Value>(&wrapped) {
            if let Some(pretty) = parse_structured_json_pretty(inner.trim()) {
                insights.push(DevInsight {
                    kind: "json_escaped".to_string(),
                    status: Some("info".to_string()),
                    label_key: "json_escaped".to_string(),
                    value: truncate_chars(&pretty.replace('\n', " "), 96),
                });
                transforms.push(DevTransform {
                    id: "json_unescape".to_string(),
                    output: pretty,
                });
                return true;
            }
        }
    }

    false
}

fn parse_structured_json_pretty(s: &str) -> Option<String> {
    if !((s.starts_with('{') && s.ends_with('}')) || (s.starts_with('[') && s.ends_with(']'))) {
        return None;
    }
    let val = serde_json::from_str::<Value>(s).ok()?;
    serde_json::to_string_pretty(&val).ok()
}

// MARK: - 5. URL & Query

fn try_inspect_url(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) {
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return;
    }

    let is_http = trimmed.starts_with("http://") || trimmed.starts_with("https://");

    if trimmed.contains('%') {
        if let Some(decoded) = percent_decode_utf8(trimmed, false) {
            if decoded != trimmed {
                if is_http || trimmed.contains('=') || trimmed.contains('/') {
                    insights.push(DevInsight {
                        kind: "url_decoded".to_string(),
                        status: Some("info".to_string()),
                        label_key: "url_decoded".to_string(),
                        value: truncate_chars(&decoded, 96),
                    });
                }
                transforms.push(DevTransform {
                    id: "url_decode".to_string(),
                    output: decoded,
                });
            }
        }
    }

    if is_http {
        if let Some(q_idx) = trimmed.find('?') {
            let after_q = &trimmed[q_idx + 1..];
            let query = after_q.split('#').next().unwrap_or(after_q);
            if !query.is_empty() && query.contains('=') {
                let (pairs, json_pretty) = parse_query_to_json(query);
                if !pairs.is_empty() {
                    let preview = pairs
                        .iter()
                        .take(3)
                        .map(|(k, v)| format!("{k}={}", truncate_chars(v, 24)))
                        .collect::<Vec<_>>()
                        .join(" · ");
                    let suffix = if pairs.len() > 3 {
                        format!(" (+{})", pairs.len() - 3)
                    } else {
                        String::new()
                    };
                    insights.push(DevInsight {
                        kind: "url_query".to_string(),
                        status: Some("info".to_string()),
                        label_key: "url_query".to_string(),
                        value: format!("{preview}{suffix}"),
                    });
                    if let Some(json_str) = json_pretty {
                        transforms.push(DevTransform {
                            id: "url_query_json".to_string(),
                            output: json_str,
                        });
                    }
                }
            }
        }
    }

    if trimmed.len() <= 1024 && (is_http || trimmed.chars().any(|c| !c.is_ascii() || c == ' ')) {
        let encoded = percent_encode_utf8(trimmed);
        if encoded != trimmed {
            transforms.push(DevTransform {
                id: "url_encode".to_string(),
                output: encoded,
            });
        }
    }
}

fn parse_query_to_json(query: &str) -> (Vec<(String, String)>, Option<String>) {
    let mut pairs = Vec::new();
    let mut map: Map<String, Value> = Map::new();

    for segment in query.split('&') {
        if segment.is_empty() {
            continue;
        }
        let (raw_k, raw_v) = match segment.split_once('=') {
            Some((k, v)) => (k, v),
            None => (segment, ""),
        };
        let k = percent_decode_utf8(raw_k, true).unwrap_or_else(|| raw_k.to_string());
        let v = percent_decode_utf8(raw_v, true).unwrap_or_else(|| raw_v.to_string());
        if k.is_empty() {
            continue;
        }
        pairs.push((k.clone(), v.clone()));
        match map.get_mut(&k) {
            Some(Value::Array(arr)) => arr.push(Value::String(v)),
            Some(existing) => {
                let prev = existing.take();
                *existing = Value::Array(vec![prev, Value::String(v)]);
            }
            None => {
                map.insert(k, Value::String(v));
            }
        }
    }

    let json = if map.is_empty() {
        None
    } else {
        serde_json::to_string_pretty(&Value::Object(map)).ok()
    };
    (pairs, json)
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn percent_decode_utf8(input: &str, plus_as_space: bool) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    let mut decoded_any = false;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                decoded_any = true;
                continue;
            }
        }
        if plus_as_space && bytes[i] == b'+' {
            out.push(b' ');
            decoded_any = true;
        } else {
            out.push(bytes[i]);
        }
        i += 1;
    }
    if !decoded_any {
        return None;
    }
    String::from_utf8(out).ok()
}

fn percent_encode_utf8(input: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(input.len() + 16);
    for &b in input.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0F) as usize] as char);
        }
    }
    out
}

// MARK: - 6. Base64 Decode

fn try_inspect_base64_decode(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) {
    if trimmed.len() < 8
        || trimmed.len() > 65_536
        || trimmed.contains(char::is_whitespace)
        || trimmed.starts_with("http://")
        || trimmed.starts_with("https://")
    {
        return;
    }

    let valid_b64_chars = trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'-' | b'_'));
    if !valid_b64_chars {
        return;
    }

    // Avoid decoding plain single words like "localhost" or "Password" unless padded or clearly base64
    let looks_like_b64 = trimmed.ends_with('=')
        || trimmed.contains('+')
        || trimmed.contains('/')
        || (trimmed.len().is_multiple_of(4)
            && trimmed.len() >= 12
            && trimmed.bytes().any(|b| b.is_ascii_digit())
            && trimmed.bytes().any(|b| b.is_ascii_uppercase())
            && trimmed.bytes().any(|b| b.is_ascii_lowercase()));
    if !looks_like_b64 {
        return;
    }

    let decoded_bytes = STANDARD
        .decode(trimmed)
        .or_else(|_| decode_b64url(trimmed).ok_or(()))
        .ok();
    let Some(bytes) = decoded_bytes else {
        return;
    };
    let Ok(text) = String::from_utf8(bytes) else {
        return;
    };
    if text.is_empty() || text == trimmed {
        return;
    }
    // Reject binary garbage: require printable characters or standard whitespace
    if text
        .chars()
        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return;
    }

    insights.push(DevInsight {
        kind: "base64".to_string(),
        status: Some("info".to_string()),
        label_key: "base64".to_string(),
        value: truncate_chars(&text.replace('\n', " "), 96),
    });
    transforms.push(DevTransform {
        id: "base64_decode".to_string(),
        output: text,
    });
}

// MARK: - 7. Secret / PII Redaction

const MAX_REDACT_BYTES: usize = 200_000;

/// High-precision check used by clipboard auto-skip (`ignore_secrets`) to detect
/// private keys, API keys, Bearer tokens, and secret key-value assignments without
/// triggering false positives on normal emails, IPs, URLs, or bare JWTs.
pub fn contains_secret_material(input: &str) -> bool {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return false;
    }

    // 1. PEM private keys (RSA / EC / OPENSSH / PKCS8 / PGP)
    const PEM_BEGIN: &[u8] = b"-----BEGIN ";
    for (index, _) in input.as_bytes().windows(PEM_BEGIN.len()).enumerate().filter(|(_, bytes)| {
        bytes[0] == b'-' && bytes.eq_ignore_ascii_case(PEM_BEGIN)
    }) {
        let line = input[index..].lines().next().unwrap_or("");
        if line.len() <= 120 {
            let line = line.to_ascii_uppercase();
            if line.contains("PRIVATE KEY-----") || line.contains("PRIVATE KEY BLOCK-----") {
                return true;
            }
        }
    }

    // 2. Known high-confidence API key / token prefixes
    const SECRET_PREFIXES: &[(&str, usize)] = &[
        ("sk-proj-", 12),
        ("sk-ant-", 12),
        ("sk_live_", 12),
        ("rk_live_", 12),
        ("whsec_", 12),
        ("sk-", 16),
        ("github_pat_", 16),
        ("ghp_", 16),
        ("gho_", 16),
        ("ghu_", 16),
        ("ghs_", 16),
        ("ghr_", 16),
        ("glpat-", 12),
        ("xoxb-", 12),
        ("xoxp-", 12),
        ("AKIA", 12),
        ("ASIA", 12),
        ("AIza", 16),
        ("hf_", 16),
        ("npm_", 16),
        ("pypi-", 16),
    ];
    let bytes = input.as_bytes();
    for &(prefix, min_tail) in SECRET_PREFIXES {
        let p_len = prefix.len();
        let mut search_from = 0;
        while let Some(rel) = input[search_from..].find(prefix) {
            let i = search_from + rel;
            let boundary_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
            if boundary_ok {
                let mut end = i + p_len;
                while end < bytes.len() && is_token_char(bytes[end]) {
                    end += 1;
                }
                if end - (i + p_len) >= min_tail && !is_placeholder_secret(&input[i + p_len..end]) {
                    return true;
                }
            }
            search_from = i + p_len;
        }
    }

    // 3. Bearer <token> (length >= 12)
    let lower = input.to_ascii_lowercase();
    let mut search_from = 0;
    while let Some(rel) = lower[search_from..].find("bearer ") {
        let i = search_from + rel;
        let boundary_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        let tok_start = i + 7;
        if boundary_ok && tok_start < bytes.len() {
            let mut end = tok_start;
            while end < bytes.len() && is_token_char(bytes[end]) {
                end += 1;
            }
            if end - tok_start >= 12 && !is_placeholder_secret(&input[tok_start..end]) {
                return true;
            }
        }
        search_from = tok_start;
    }

    // 4. Sensitive key=value / "key": "value" pairs with non-placeholder values (>= 6 chars)
    const SKIP_SECRET_KEYS: &[&str] = &[
        "password",
        "passwd",
        "secret",
        "api_key",
        "apikey",
        "access_token",
        "refresh_token",
        "auth_token",
        "client_secret",
        "private_key",
        "session_id",
        "token",
    ];
    let mut i = 0;
    while i < bytes.len() {
        let prev_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        if prev_ok {
            for &key in SKIP_SECRET_KEYS {
                if lower[i..].starts_with(key) {
                    let mut p = i + key.len();
                    if p < bytes.len() && (bytes[p] == b'"' || bytes[p] == b'\'') {
                        p += 1;
                    }
                    while p < bytes.len() && bytes[p] == b' ' {
                        p += 1;
                    }
                    if p < bytes.len() && (bytes[p] == b'=' || bytes[p] == b':') {
                        p += 1;
                        while p < bytes.len() && bytes[p] == b' ' {
                            p += 1;
                        }
                        let val = if p < bytes.len() && (bytes[p] == b'"' || bytes[p] == b'\'') {
                            let quote = bytes[p];
                            let val_start = p + 1;
                            let mut val_end = val_start;
                            while val_end < bytes.len()
                                && bytes[val_end] != quote
                                && bytes[val_end] != b'\n'
                                && bytes[val_end] != b'\r'
                            {
                                val_end += 1;
                            }
                            &input[val_start..val_end]
                        } else {
                            let val_start = p;
                            let mut val_end = val_start;
                            while val_end < bytes.len()
                                && !bytes[val_end].is_ascii_whitespace()
                                && !matches!(bytes[val_end], b'&' | b';' | b',' | b'}' | b']' | b'"' | b'\'')
                            {
                                val_end += 1;
                            }
                            &input[val_start..val_end]
                        };
                        if val.len() >= 6 && !is_placeholder_secret(val) {
                            return true;
                        }
                    }
                }
            }
        }
        let ch = input[i..].chars().next().unwrap();
        i += ch.len_utf8();
    }

    false
}

fn is_placeholder_secret(val: &str) -> bool {
    let v = val.trim();
    if v.is_empty() {
        return true;
    }
    if v.chars().all(|c| c == '*' || c == 'x' || c == 'X' || c == '.') {
        return true;
    }
    if (v.starts_with('<') && v.ends_with('>'))
        || v.starts_with("${")
        || v.starts_with("{{")
        || (v.starts_with('$')
            && v.len() > 1
            && v[1..]
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_'))
    {
        return true;
    }
    let lower = v.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "changeme"
            | "placeholder"
            | "example"
            | "redacted"
            | "undefined"
            | "null"
            | "none"
            | "true"
            | "false"
            | "empty"
            | "secret"
            | "password"
            | "your_api_key"
            | "your-api-key"
            | "your_token"
            | "your-token"
    ) || lower.starts_with("your_")
        || lower.starts_with("your-")
}

/// Redacts common developer secrets (Bearer tokens, API keys, JWTs, password/token kv pairs,
/// emails, and non-loopback IPv4 addresses) without requiring regex dependencies.
pub fn redact_secrets(input: &str) -> Option<String> {
    if input.trim().is_empty() || input.len() > MAX_REDACT_BYTES {
        return None;
    }

    let mut s = input.to_string();
    let mut changed = false;

    // 1. Bearer tokens
    s = redact_after_prefix_case_insensitive(&s, "bearer ", &mut changed);

    // 2. Known API key prefixes
    const KEY_PREFIXES: &[(&str, usize)] = &[
        ("sk-proj-", 12),
        ("sk-ant-", 12),
        ("sk-", 16),
        ("github_pat_", 16),
        ("ghp_", 16),
        ("gho_", 16),
        ("ghu_", 16),
        ("ghs_", 16),
        ("ghr_", 16),
        ("glpat-", 12),
        ("xoxb-", 12),
        ("xoxp-", 12),
        ("AKIA", 12),
        ("ASIA", 12),
        ("AIza", 16),
    ];
    for &(prefix, min_tail) in KEY_PREFIXES {
        s = redact_prefixed_token(&s, prefix, min_tail, &mut changed);
    }

    // 3. Embedded JWTs (eyJ... . eyJ... . sig)
    s = redact_embedded_jwts(&s, &mut changed);

    // 4. Sensitive key=value / "key": "value"
    s = redact_sensitive_kv(&s, &mut changed);

    // 5. Email addresses
    s = redact_emails(&s, &mut changed);

    // 6. Non-loopback IPv4 addresses
    s = redact_ipv4(&s, &mut changed);

    if changed {
        Some(s)
    } else {
        None
    }
}

fn is_token_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'+' | b'/' | b'=')
}

fn redact_after_prefix_case_insensitive(input: &str, prefix_lower: &str, changed: &mut bool) -> String {
    let lower = input.to_ascii_lowercase();
    let bytes = input.as_bytes();
    let p_len = prefix_lower.len();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        if i + p_len <= bytes.len() && lower[i..].starts_with(prefix_lower) {
            let mut end = i + p_len;
            while end < bytes.len() && is_token_char(bytes[end]) {
                end += 1;
            }
            let tok_len = end - (i + p_len);
            if tok_len >= 8 && &input[i + p_len..end] != "***" {
                out.push_str(&input[i..i + p_len]);
                out.push_str("***");
                *changed = true;
                i = end;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn redact_prefixed_token(input: &str, prefix: &str, min_tail: usize, changed: &mut bool) -> String {
    let bytes = input.as_bytes();
    let p_len = prefix.len();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let boundary_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        if boundary_ok && input[i..].starts_with(prefix) {
            let mut end = i + p_len;
            while end < bytes.len() && is_token_char(bytes[end]) {
                end += 1;
            }
            if end - (i + p_len) >= min_tail {
                out.push_str(prefix);
                out.push_str("***");
                *changed = true;
                i = end;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn redact_embedded_jwts(input: &str, changed: &mut bool) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    while i < bytes.len() {
        let boundary_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        if boundary_ok && input[i..].starts_with("eyJ") {
            let mut end = i;
            while end < bytes.len()
                && (bytes[end].is_ascii_alphanumeric()
                    || matches!(bytes[end], b'-' | b'_' | b'.' | b'='))
            {
                end += 1;
            }
            let cand = &input[i..end];
            let dot_count = cand.bytes().filter(|&b| b == b'.').count();
            if dot_count == 2 && cand.len() >= 30 {
                let parts: Vec<&str> = cand.split('.').collect();
                if parts.len() == 3 && parts[1].starts_with("eyJ") && !parts[2].is_empty() {
                    out.push_str("eyJ***.***");
                    *changed = true;
                    i = end;
                    continue;
                }
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

const SENSITIVE_KEYS: &[&str] = &[
    "password",
    "passwd",
    "secret",
    "api_key",
    "apikey",
    "access_token",
    "refresh_token",
    "auth_token",
    "token",
    "client_secret",
    "private_key",
    "session_id",
    "cookie",
];

fn redact_sensitive_kv(input: &str, changed: &mut bool) -> String {
    let lower = input.to_ascii_lowercase();
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let prev_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        let mut matched = false;
        if prev_ok {
            for &key in SENSITIVE_KEYS {
                if lower[i..].starts_with(key) {
                    let after_key = i + key.len();
                    // Allow optional closing quote before ':' or '='
                    let mut p = after_key;
                    if p < bytes.len() && (bytes[p] == b'"' || bytes[p] == b'\'') {
                        p += 1;
                    }
                    while p < bytes.len() && bytes[p] == b' ' {
                        p += 1;
                    }
                    if p < bytes.len() && (bytes[p] == b'=' || bytes[p] == b':') {
                        p += 1;
                        while p < bytes.len() && bytes[p] == b' ' {
                            p += 1;
                        }
                        if p < bytes.len() && (bytes[p] == b'"' || bytes[p] == b'\'') {
                            let quote = bytes[p];
                            let val_start = p + 1;
                            let mut val_end = val_start;
                            while val_end < bytes.len()
                                && bytes[val_end] != quote
                                && bytes[val_end] != b'\n'
                                && bytes[val_end] != b'\r'
                            {
                                val_end += 1;
                            }
                            if val_end > val_start && &input[val_start..val_end] != "***" {
                                out.push_str(&input[i..val_start]);
                                out.push_str("***");
                                *changed = true;
                                i = val_end;
                                matched = true;
                                break;
                            }
                        } else {
                            let val_start = p;
                            let mut val_end = val_start;
                            while val_end < bytes.len()
                                && !bytes[val_end].is_ascii_whitespace()
                                && !matches!(bytes[val_end], b'&' | b';' | b',' | b'}' | b']' | b'"' | b'\'')
                            {
                                val_end += 1;
                            }
                            if val_end > val_start && &input[val_start..val_end] != "***" {
                                out.push_str(&input[i..val_start]);
                                out.push_str("***");
                                *changed = true;
                                i = val_end;
                                matched = true;
                                break;
                            }
                        }
                    }
                }
            }
        }
        if !matched {
            let ch = input[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

fn redact_emails(input: &str, changed: &mut bool) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i].is_ascii_alphanumeric() {
            let start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric() || matches!(bytes[i], b'.' | b'_' | b'-' | b'+'))
            {
                i += 1;
            }
            if i < bytes.len() && bytes[i] == b'@' && i > start {
                let at_pos = i;
                let mut d = at_pos + 1;
                while d < bytes.len()
                    && (bytes[d].is_ascii_alphanumeric() || matches!(bytes[d], b'.' | b'-'))
                {
                    d += 1;
                }
                let domain = &input[at_pos + 1..d];
                if domain.contains('.')
                    && !domain.starts_with('.')
                    && !domain.ends_with('.')
                    && domain.split('.').next_back().is_some_and(|tld| tld.len() >= 2 && tld.bytes().all(|b| b.is_ascii_alphabetic()))
                {
                    out.push_str("***@");
                    out.push_str(domain);
                    *changed = true;
                    i = d;
                    continue;
                }
            }
            out.push_str(&input[start..i]);
            continue;
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn redact_ipv4(input: &str, changed: &mut bool) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let prev_ok = i == 0 || (!bytes[i - 1].is_ascii_alphanumeric() && bytes[i - 1] != b'.');
        if prev_ok && bytes[i].is_ascii_digit() {
            let mut end = i;
            while end < bytes.len() && (bytes[end].is_ascii_digit() || bytes[end] == b'.') {
                end += 1;
            }
            let next_ok = end == bytes.len() || (!bytes[end].is_ascii_alphanumeric() && bytes[end] != b'.');
            let cand = &input[i..end];
            if next_ok && is_non_loopback_ipv4(cand) {
                out.push_str("***.***.***.***");
                *changed = true;
                i = end;
                continue;
            }
            out.push_str(cand);
            i = end;
            continue;
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn is_non_loopback_ipv4(s: &str) -> bool {
    let parts: Vec<&str> = s.split('.').collect();
    if parts.len() != 4 {
        return false;
    }
    let mut octets = [0u8; 4];
    for (idx, p) in parts.iter().enumerate() {
        if p.is_empty() || p.len() > 3 || (p.len() > 1 && p.starts_with('0')) {
            return false;
        }
        match p.parse::<u8>() {
            Ok(v) => octets[idx] = v,
            Err(_) => return false,
        }
    }
    // Keep loopback & unspecified addresses readable
    !(octets == [127, 0, 0, 1] || octets == [0, 0, 0, 0])
}

// MARK: - 1b. cURL Command Parser & Secret Redactor

fn try_inspect_curl(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) -> bool {
    let stripped = trimmed
        .strip_prefix("$ ")
        .or_else(|| trimmed.strip_prefix("> "))
        .unwrap_or(trimmed)
        .trim_start();
    let lower_head = stripped.get(..5).map(|s| s.to_ascii_lowercase());
    let starts_curl = match lower_head.as_deref() {
        Some(h) if h.starts_with("curl") => stripped
            .as_bytes()
            .get(4)
            .is_some_and(|b| b.is_ascii_whitespace()),
        _ => false,
    };
    if !starts_curl {
        return false;
    }

    let tokens = tokenize_shell_curl(stripped);
    if tokens.len() < 2 {
        return false;
    }

    let mut method: Option<String> = None;
    let mut force_get = false;
    let mut url: Option<String> = None;
    let mut headers: Vec<(String, String)> = Vec::new();
    let mut cookies: Vec<String> = Vec::new();
    let mut user_auth: Option<String> = None;
    let mut body_parts: Vec<(&str, &str)> = Vec::new();

    let mut i = 1usize;
    while i < tokens.len() {
        let tok = tokens[i].as_str();
        if tok == "-X" || tok == "--request" {
            if let Some(val) = tokens.get(i + 1) {
                method = Some(val.clone());
                i += 2;
                continue;
            }
        } else if let Some(rest) = tok.strip_prefix("-X").filter(|s| !s.is_empty()) {
            method = Some(rest.to_string());
            i += 1;
            continue;
        } else if tok == "--url" {
            if let Some(val) = tokens.get(i + 1) {
                url = Some(val.clone());
                i += 2;
                continue;
            }
        } else if tok == "-H" || tok == "--header" {
            if let Some(val) = tokens.get(i + 1) {
                headers.push(split_header(val));
                i += 2;
                continue;
            }
        } else if let Some(rest) = tok.strip_prefix("-H").filter(|s| !s.is_empty()) {
            headers.push(split_header(rest));
            i += 1;
            continue;
        } else if matches!(
            tok,
            "-d" | "--data" | "--data-raw" | "--data-binary" | "--data-ascii" | "--data-urlencode"
        ) {
            if let Some(val) = tokens.get(i + 1) {
                body_parts.push((tok, val));
                i += 2;
                continue;
            }
        } else if tok == "--json" {
            if let Some(val) = tokens.get(i + 1) {
                body_parts.push((tok, val));
                if !headers
                    .iter()
                    .any(|(k, _)| k.eq_ignore_ascii_case("content-type"))
                {
                    headers.push(("Content-Type".to_string(), "application/json".to_string()));
                }
                i += 2;
                continue;
            }
        } else if let Some(rest) = tok.strip_prefix("-d").filter(|s| !s.is_empty()) {
            body_parts.push(("-d", rest));
            i += 1;
            continue;
        } else if tok == "-F" || tok == "--form" {
            if let Some(val) = tokens.get(i + 1) {
                body_parts.push((tok, val));
                i += 2;
                continue;
            }
        } else if tok == "-b" || tok == "--cookie" {
            if let Some(val) = tokens.get(i + 1) {
                cookies.push(val.clone());
                i += 2;
                continue;
            }
        } else if tok == "-u" || tok == "--user" {
            if let Some(val) = tokens.get(i + 1) {
                user_auth = Some(val.clone());
                i += 2;
                continue;
            }
        } else if tok == "-G" || tok == "--get" {
            force_get = true;
            i += 1;
            continue;
        } else if matches!(
            tok,
            "-A" | "--user-agent"
                | "-e"
                | "--referer"
                | "-o"
                | "--output"
                | "-x"
                | "--proxy"
                | "--connect-timeout"
                | "-m"
                | "--max-time"
                | "--resolve"
        ) {
            i += 2;
            continue;
        } else if !tok.starts_with('-') && url.is_none() && looks_like_curl_url(tok) {
            url = Some(tok.to_string());
            i += 1;
            continue;
        }
        i += 1;
    }

    let Some(raw_url) = url else {
        return false;
    };

    let explicit_method = method.is_some();
    let resolved_method = if let Some(m) = method {
        m
    } else if force_get {
        "GET".to_string()
    } else if !body_parts.is_empty() {
        "POST".to_string()
    } else {
        "GET".to_string()
    };

    let safe_url = redact_curl_url(&raw_url);
    let short_target = safe_url
        .strip_prefix("https://")
        .or_else(|| safe_url.strip_prefix("http://"))
        .unwrap_or(&safe_url);
    let short_no_query = short_target.split('?').next().unwrap_or(short_target);
    let summary_insight = if headers.is_empty() {
        format!("{resolved_method} {}", truncate_chars(short_no_query, 44))
    } else {
        format!(
            "{resolved_method} {} · {}H",
            truncate_chars(short_no_query, 36),
            headers.len()
        )
    };
    insights.push(DevInsight {
        kind: "curl".to_string(),
        status: Some("info".to_string()),
        label_key: "curl".to_string(),
        value: summary_insight,
    });

    // Build structured JSON summary
    let mut doc = Map::new();
    doc.insert("method".to_string(), Value::String(resolved_method.clone()));
    doc.insert("url".to_string(), Value::String(raw_url.clone()));
    let joined = body_parts
        .iter()
        .map(|(_, v)| *v)
        .collect::<Vec<_>>()
        .join("&");
    let mut query = raw_url
        .split('#')
        .next()
        .unwrap_or_default()
        .split_once('?')
        .map_or(String::new(), |(_, q)| q.to_owned());
    if force_get && !joined.is_empty() {
        if !query.is_empty() {
            query.push('&');
        }
        query.push_str(&joined);
    }
    let parsed_q = parse_curl_query(&query);
    if !parsed_q.is_empty() {
        doc.insert("query".to_string(), Value::Object(parsed_q));
    }
    if !headers.is_empty() {
        let mut h_map = Map::new();
        for (k, v) in &headers {
            h_map.insert(k.clone(), Value::String(v.clone()));
        }
        doc.insert("headers".to_string(), Value::Object(h_map));
    }
    if !cookies.is_empty() {
        doc.insert(
            "cookies".to_string(),
            Value::Array(cookies.iter().map(|c| Value::String(c.clone())).collect()),
        );
    }
    if !force_get && !body_parts.is_empty() {
        let body_val =
            serde_json::from_str::<Value>(joined.trim()).unwrap_or(Value::String(joined));
        doc.insert("body".to_string(), body_val);
    }
    if let Ok(pretty) = serde_json::to_string_pretty(&Value::Object(doc)) {
        transforms.push(DevTransform {
            id: "curl_summary".to_string(),
            output: pretty,
        });
    }

    // Build redacted cURL command safe to share in chat / issues
    let mut redacted_any = safe_url != raw_url;
    let mut command = String::from("curl");
    if force_get {
        command.push_str(" -G");
    }
    if explicit_method {
        command.push_str(" -X ");
        command.push_str(&shell_single_quote(&resolved_method));
    }
    command.push(' ');
    command.push_str(&shell_single_quote(&safe_url));
    let mut parts = vec![command];
    for (k, v) in &headers {
        let safe_val = if is_sensitive_curl_header(k) || v.len() > MAX_REDACT_BYTES {
            redacted_any = true;
            redact_header_value(v)
        } else {
            match redact_secrets(v) {
                Some(r) if r != *v => {
                    redacted_any = true;
                    r
                }
                _ => v.clone(),
            }
        };
        parts.push(format!(
            "  -H {}",
            shell_single_quote(&format!("{k}: {safe_val}"))
        ));
    }
    if !cookies.is_empty() {
        redacted_any = true;
        parts.push("  -b '<REDACTED>'".to_string());
    }
    if user_auth.is_some() {
        redacted_any = true;
        parts.push("  -u '<REDACTED>'".to_string());
    }
    for (flag, body) in body_parts {
        let safe_body = redact_curl_body(flag, body);
        redacted_any |= safe_body != body;
        parts.push(format!("  {flag} {}", shell_single_quote(&safe_body)));
    }
    if redacted_any {
        transforms.push(DevTransform {
            id: "curl_redact".to_string(),
            output: parts.join(" \\\n"),
        });
    }

    true
}

fn sensitive_field(key: &str) -> bool {
    let normalized = key.trim().to_ascii_lowercase().replace('-', "_");
    is_sensitive_curl_header(key) || SENSITIVE_KEYS.iter().any(|k| normalized.ends_with(k))
}

// Preserve the original escaping and ordering of non-sensitive form fields.
fn redact_form_fields(raw: &str) -> String {
    raw.split('&')
        .map(|field| {
            if let Some((key, _)) = field.split_once('=') {
                let decoded = percent_decode_simple(key);
                if decoded.split(['[', ']', '.']).any(sensitive_field) {
                    return format!("{key}=***");
                }
            }
            redact_secrets(field).unwrap_or_else(|| field.to_owned())
        })
        .collect::<Vec<_>>()
        .join("&")
}

fn redact_curl_url(raw: &str) -> String {
    if raw.len() > MAX_REDACT_BYTES {
        return "<REDACTED>".into();
    }
    // Parse the authority separately so passwords containing punctuation are never
    // treated as email addresses. Keep signed URLs byte-exact outside replacements.
    let (address, query) = raw.split_once('?').unwrap_or((raw, ""));
    let start = address.find("://").map_or(0, |pos| pos + 3);
    let authority = address[start..]
        .split(['/', '#'])
        .next()
        .unwrap_or_default();
    let mut safe = match authority.rfind('@') {
        Some(i) => format!("{}{}", &address[..start], &address[start + i + 1..]),
        None => address.to_owned(),
    };
    safe = redact_secrets(&safe).unwrap_or(safe);
    if raw.contains('?') {
        safe.push('?');
        safe.push_str(&redact_form_fields(query));
    }
    safe
}

fn redact_json_fields(value: &mut Value) -> bool {
    let mut changed = false;
    match value {
        Value::Object(fields) => {
            for (key, v) in fields {
                if sensitive_field(key) {
                    *v = Value::String("***".into());
                    changed = true;
                } else {
                    changed |= redact_json_fields(v);
                }
            }
        }
        Value::Array(items) => {
            for item in items {
                changed |= redact_json_fields(item);
            }
        }
        Value::String(s) => {
            if let Some(safe) = redact_secrets(s) {
                *s = safe;
                changed = true;
            }
        }
        _ => {}
    }
    changed
}

fn redact_curl_body(flag: &str, body: &str) -> String {
    if body.len() > MAX_REDACT_BYTES {
        return "<REDACTED>".into();
    }
    if matches!(flag, "--data-urlencode" | "-F" | "--form") {
        // One argument is a single field: an ampersand in the value is literal.
        if let Some((name, value)) = body.split_once('=') {
            let key = percent_decode_simple(name);
            if key.split(['[', ']', '.']).any(sensitive_field) || value.starts_with(['@', '<']) {
                return format!("{name}=***");
            }
        } else {
            return "<REDACTED>".into();
        }
    }
    if body.trim_start().starts_with(['{', '[']) {
        let Ok(mut json) = serde_json::from_str::<Value>(body) else {
            return "<REDACTED>".into();
        };
        if redact_json_fields(&mut json) {
            return json.to_string();
        }
        return body.to_owned();
    }
    if body.contains('=') && !body.contains(['\n', '\r']) {
        return redact_form_fields(body);
    }
    // Opaque bodies cannot be reliably checked for structured secrets.
    "<REDACTED>".into()
}

fn tokenize_shell_curl(input: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut has_token = false;
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0usize;

    while i < chars.len() {
        let c = chars[i];
        // Handle Unix `\` / Windows cmd `^` / PowerShell `` ` `` line continuations
        if (c == '\\' || c == '^' || c == '`') && i + 1 < chars.len() {
            if chars[i + 1] == '\n' {
                i += 2;
                continue;
            }
            if chars[i + 1] == '\r' && i + 2 < chars.len() && chars[i + 2] == '\n' {
                i += 3;
                continue;
            }
        }
        if c.is_whitespace() {
            if has_token {
                tokens.push(std::mem::take(&mut current));
                has_token = false;
            }
            i += 1;
            continue;
        }
        // ANSI-C quoting: $'...'
        if c == '$' && i + 1 < chars.len() && chars[i + 1] == '\'' {
            has_token = true;
            i += 2;
            while i < chars.len() && chars[i] != '\'' {
                if chars[i] == '\\' && i + 1 < chars.len() {
                    i += 1;
                    match chars[i] {
                        'n' => current.push('\n'),
                        'r' => current.push('\r'),
                        't' => current.push('\t'),
                        other => current.push(other),
                    }
                } else {
                    current.push(chars[i]);
                }
                i += 1;
            }
            if i < chars.len() {
                i += 1;
            }
            continue;
        }
        if c == '\'' {
            has_token = true;
            i += 1;
            while i < chars.len() && chars[i] != '\'' {
                current.push(chars[i]);
                i += 1;
            }
            if i < chars.len() {
                i += 1;
            }
            continue;
        }
        if c == '"' {
            has_token = true;
            i += 1;
            while i < chars.len() && chars[i] != '"' {
                if chars[i] == '\\' && i + 1 < chars.len() {
                    let next = chars[i + 1];
                    if matches!(next, '"' | '\\' | '$' | '`') {
                        current.push(next);
                        i += 2;
                        continue;
                    }
                }
                current.push(chars[i]);
                i += 1;
            }
            if i < chars.len() {
                i += 1;
            }
            continue;
        }
        if (c == '\\' || c == '^') && i + 1 < chars.len() {
            has_token = true;
            current.push(chars[i + 1]);
            i += 2;
            continue;
        }
        has_token = true;
        current.push(c);
        i += 1;
    }

    if has_token {
        tokens.push(current);
    }
    tokens
}

fn split_header(raw: &str) -> (String, String) {
    match raw.split_once(':') {
        Some((k, v)) => (k.trim().to_string(), v.trim().to_string()),
        None => (raw.trim().to_string(), String::new()),
    }
}

fn looks_like_curl_url(token: &str) -> bool {
    let lower = token.to_ascii_lowercase();
    lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with("localhost")
        || token.contains("://")
        || (token.contains('.') && token.contains('/'))
}

fn is_sensitive_curl_header(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "authorization"
            | "proxy-authorization"
            | "cookie"
            | "set-cookie"
            | "x-api-key"
            | "x-auth-token"
            | "x-access-token"
            | "x-csrf-token"
            | "x-xsrf-token"
            | "api-key"
            | "apikey"
            | "token"
            | "x-token"
    ) || lower.contains("secret")
        || lower.contains("password")
        || lower.contains("signature")
}

fn redact_header_value(val: &str) -> String {
    let trimmed = val.trim();
    if let Some((scheme, rest)) = trimmed.split_once(' ') {
        if matches!(
            scheme.to_ascii_lowercase().as_str(),
            "bearer" | "basic" | "token" | "digest" | "aws4-hmac-sha256"
        ) && !rest.trim().is_empty()
        {
            return format!("{scheme} <REDACTED>");
        }
    }
    "<REDACTED>".to_string()
}

fn shell_single_quote(s: &str) -> String {
    if !s.contains('\'') {
        return format!("'{s}'");
    }
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn parse_curl_query(query: &str) -> Map<String, Value> {
    let mut map = Map::new();
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (rk, rv) = pair.split_once('=').unwrap_or((pair, ""));
        let key = percent_decode_simple(rk);
        let val = percent_decode_simple(rv);
        if key.is_empty() {
            continue;
        }
        match map.get_mut(&key) {
            Some(Value::Array(arr)) => arr.push(Value::String(val)),
            Some(existing) => {
                let prev = existing.take();
                *existing = Value::Array(vec![prev, Value::String(val)]);
            }
            None => {
                map.insert(key, Value::String(val));
            }
        }
    }
    map
}

fn percent_decode_simple(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((h << 4) | l) as u8);
                i += 3;
                continue;
            }
            out.push(bytes[i]);
            i += 1;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| s.to_string())
}

// MARK: - 1c. Cron Expression Parser & Next-5-Runs Scheduler

struct ParsedCron {
    has_seconds: bool,
    sec: u64,
    min: u64,
    hour: u64,
    dom: u64,
    month: u64,
    dow: u64,
    dom_wildcard: bool,
    dow_wildcard: bool,
    raw_fields: Vec<String>,
}

fn try_inspect_cron(
    trimmed: &str,
    insights: &mut Vec<DevInsight>,
    transforms: &mut Vec<DevTransform>,
) -> bool {
    if trimmed.len() > 120 || trimmed.contains('\n') || trimmed.contains('\r') {
        return false;
    }
    let Some(cron) = parse_cron_expression(trimmed) else {
        return false;
    };
    let runs = next_cron_runs(&cron, Local::now(), 5);
    if runs.is_empty() {
        return false;
    }

    let fmt = if cron.has_seconds {
        "%Y-%m-%d %H:%M:%S"
    } else {
        "%Y-%m-%d %H:%M"
    };
    let first_str = runs[0].format(fmt).to_string();
    let extra = runs.len().saturating_sub(1);
    let insight_val = if extra > 0 {
        format!("{first_str} (+{extra})")
    } else {
        first_str
    };
    insights.push(DevInsight {
        kind: "cron".to_string(),
        status: Some("info".to_string()),
        label_key: "cron".to_string(),
        value: insight_val,
    });

    let fields_line = if cron.has_seconds {
        format!(
            "sec={} | min={} | hour={} | dom={} | month={} | dow={}",
            cron.raw_fields[0],
            cron.raw_fields[1],
            cron.raw_fields[2],
            cron.raw_fields[3],
            cron.raw_fields[4],
            cron.raw_fields[5]
        )
    } else {
        format!(
            "min={} | hour={} | dom={} | month={} | dow={}",
            cron.raw_fields[0],
            cron.raw_fields[1],
            cron.raw_fields[2],
            cron.raw_fields[3],
            cron.raw_fields[4]
        )
    };

    let mut lines = vec![
        format!("Expression: {trimmed}"),
        format!("Fields:     {fields_line}"),
        String::new(),
        format!("Next {} runs (Local):", runs.len()),
    ];
    for (idx, dt) in runs.iter().enumerate() {
        lines.push(format!(
            "{}. {} ({})",
            idx + 1,
            dt.format("%Y-%m-%d %H:%M:%S"),
            dt.format("%a")
        ));
    }

    transforms.push(DevTransform {
        id: "cron_schedule".to_string(),
        output: lines.join("\n"),
    });
    true
}

fn parse_cron_expression(trimmed: &str) -> Option<ParsedCron> {
    let expanded: String = match trimmed.to_ascii_lowercase().as_str() {
        "@hourly" => "0 * * * *".to_string(),
        "@daily" | "@midnight" => "0 0 * * *".to_string(),
        "@weekly" => "0 0 * * 0".to_string(),
        "@monthly" => "0 0 1 * *".to_string(),
        "@yearly" | "@annually" => "0 0 1 1 *".to_string(),
        _ => {
            // Require at least one cron syntax metacharacter so plain prose or 5 numbers never trigger.
            if !trimmed
                .bytes()
                .any(|b| matches!(b, b'*' | b'/' | b',' | b'-' | b'?'))
            {
                return None;
            }
            trimmed.to_string()
        }
    };

    let parts: Vec<&str> = expanded.split_whitespace().collect();
    if parts.len() != 5 && parts.len() != 6 {
        return None;
    }

    let has_seconds = parts.len() == 6;
    let offset = usize::from(has_seconds);

    let sec = if has_seconds {
        parse_cron_field(parts[0], 0, 59, None)?
    } else {
        1u64 // second 0 only
    };
    let min = parse_cron_field(parts[offset], 0, 59, None)?;
    let hour = parse_cron_field(parts[offset + 1], 0, 23, None)?;
    let dom_raw = parts[offset + 2];
    let dom_wildcard = dom_raw == "*" || dom_raw == "?";
    let dom = parse_cron_field(dom_raw, 1, 31, None)?;
    let month = parse_cron_field(parts[offset + 3], 1, 12, Some(CronNameKind::Month))?;
    let dow_raw = parts[offset + 4];
    let dow_wildcard = dow_raw == "*" || dow_raw == "?";
    let dow = parse_cron_field(dow_raw, 0, 7, Some(CronNameKind::Dow))?;

    Some(ParsedCron {
        has_seconds,
        sec,
        min,
        hour,
        dom,
        month,
        dow,
        dom_wildcard,
        dow_wildcard,
        raw_fields: parts.into_iter().map(str::to_string).collect(),
    })
}

#[derive(Clone, Copy)]
enum CronNameKind {
    Month,
    Dow,
}

fn parse_cron_atom(token: &str, min: u32, max: u32, names: Option<CronNameKind>) -> Option<u32> {
    if let Ok(v) = token.parse::<u32>() {
        return (v >= min && v <= max).then_some(v);
    }
    let upper = token.to_ascii_uppercase();
    match names? {
        CronNameKind::Month => match upper.as_str() {
            "JAN" => Some(1),
            "FEB" => Some(2),
            "MAR" => Some(3),
            "APR" => Some(4),
            "MAY" => Some(5),
            "JUN" => Some(6),
            "JUL" => Some(7),
            "AUG" => Some(8),
            "SEP" => Some(9),
            "OCT" => Some(10),
            "NOV" => Some(11),
            "DEC" => Some(12),
            _ => None,
        },
        CronNameKind::Dow => match upper.as_str() {
            "SUN" => Some(0),
            "MON" => Some(1),
            "TUE" => Some(2),
            "WED" => Some(3),
            "THU" => Some(4),
            "FRI" => Some(5),
            "SAT" => Some(6),
            _ => None,
        },
    }
}

fn parse_cron_field(field: &str, min: u32, max: u32, names: Option<CronNameKind>) -> Option<u64> {
    if field.is_empty() {
        return None;
    }
    let mut mask = 0u64;
    for part in field.split(',') {
        if part.is_empty() {
            return None;
        }
        let (range_part, step) = match part.split_once('/') {
            Some((lhs, rhs)) => {
                let s = rhs.parse::<u32>().ok()?;
                if s == 0 || s > 60 {
                    return None;
                }
                (lhs, s)
            }
            None => (part, 1),
        };

        let (start, end) = if range_part == "*" || range_part == "?" {
            let eff_max = if matches!(names, Some(CronNameKind::Dow)) {
                6
            } else {
                max
            };
            (min, eff_max)
        } else if let Some((a, b)) = range_part.split_once('-') {
            let lo = parse_cron_atom(a, min, max, names)?;
            let hi = parse_cron_atom(b, min, max, names)?;
            if lo > hi {
                return None;
            }
            (lo, hi)
        } else {
            let single = parse_cron_atom(range_part, min, max, names)?;
            if part.contains('/') {
                let eff_max = if matches!(names, Some(CronNameKind::Dow)) {
                    6
                } else {
                    max
                };
                (single, eff_max)
            } else {
                (single, single)
            }
        };

        let mut v = start;
        while v <= end {
            let bit = if matches!(names, Some(CronNameKind::Dow)) && v == 7 {
                0
            } else {
                v
            };
            if bit < 64 {
                mask |= 1u64 << bit;
            }
            v = v.saturating_add(step);
            if step == 0 {
                break;
            }
        }
    }
    (mask != 0).then_some(mask)
}

fn cron_day_matches(cron: &ParsedCron, date: NaiveDate) -> bool {
    let dom_hit = (cron.dom & (1u64 << date.day())) != 0;
    let dow_num = date.weekday().num_days_from_sunday();
    let dow_hit = (cron.dow & (1u64 << dow_num)) != 0;
    if cron.dom_wildcard && cron.dow_wildcard {
        true
    } else if cron.dom_wildcard {
        dow_hit
    } else if cron.dow_wildcard {
        dom_hit
    } else {
        dom_hit || dow_hit
    }
}

fn next_cron_runs(cron: &ParsedCron, now: DateTime<Local>, count: usize) -> Vec<DateTime<Local>> {
    let mut results = Vec::with_capacity(count);
    let mut cur = if cron.has_seconds {
        (now.naive_local() + Duration::seconds(1))
            .with_nanosecond(0)
            .unwrap_or_else(|| now.naive_local())
    } else {
        let base = now
            .naive_local()
            .with_second(0)
            .and_then(|d| d.with_nanosecond(0))
            .unwrap_or_else(|| now.naive_local());
        base + Duration::minutes(1)
    };
    // A leap-day schedule can skip a century year. Even then the gap is at most 8 years.
    let max_year = cur.year() + 8 * count as i32;

    let mut guard = 0usize;
    while results.len() < count && cur.year() <= max_year && guard < 100_000 {
        guard += 1;
        // 1. Month
        if (cron.month & (1u64 << cur.month())) == 0 {
            let (ny, nm) = if cur.month() == 12 {
                (cur.year() + 1, 1)
            } else {
                (cur.year(), cur.month() + 1)
            };
            let Some(next_date) = NaiveDate::from_ymd_opt(ny, nm, 1) else {
                break;
            };
            cur = next_date.and_hms_opt(0, 0, 0).unwrap();
            continue;
        }
        // 2. Day of month / Day of week
        if !cron_day_matches(cron, cur.date()) {
            let Some(next_date) = cur.date().succ_opt() else {
                break;
            };
            cur = next_date.and_hms_opt(0, 0, 0).unwrap();
            continue;
        }
        // 3. Hour
        if (cron.hour & (1u64 << cur.hour())) == 0 {
            cur = cur
                .with_minute(0)
                .and_then(|d| d.with_second(0))
                .unwrap_or(cur)
                + Duration::hours(1);
            continue;
        }
        // 4. Minute
        if (cron.min & (1u64 << cur.minute())) == 0 {
            cur = cur.with_second(0).unwrap_or(cur) + Duration::minutes(1);
            continue;
        }
        // 5. Second
        if (cron.sec & (1u64 << cur.second())) == 0 {
            cur += Duration::seconds(1);
            continue;
        }

        if let Some(dt) = Local.from_local_datetime(&cur).earliest() {
            results.push(dt);
        }
        cur += if cron.has_seconds {
            Duration::seconds(1)
        } else {
            Duration::minutes(1)
        };
    }

    results
}

// MARK: - 8. Single-line Normalization

fn collapse_to_single_line(raw: &str) -> Option<String> {
    if !raw.contains('\n') && !raw.contains('\r') && !raw.contains("  ") && !raw.contains('\t') {
        return None;
    }
    let joined = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if joined.is_empty() {
        None
    } else {
        Some(joined)
    }
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut iter = s.chars();
    let collected: String = iter.by_ref().take(max_chars).collect();
    if iter.next().is_some() {
        format!("{collected}…")
    } else {
        collected
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jwt_detection_and_decode() {
        let header = URL_SAFE_NO_PAD.encode(r#"{"alg":"HS256","typ":"JWT"}"#);
        let payload = URL_SAFE_NO_PAD.encode(r#"{"sub":"dev-42","exp":1700000000}"#);
        let token = format!("{header}.{payload}.signature_part");

        let res = inspect_text(&token);
        assert!(res.insights.iter().any(|i| i.kind == "jwt" && i.status.as_deref() == Some("expired")));
        let tf = res.transforms.iter().find(|t| t.id == "jwt_decode").expect("jwt_decode missing");
        let parsed: Value = serde_json::from_str(&tf.output).unwrap();
        assert_eq!(parsed["header"]["alg"], "HS256");
        assert_eq!(parsed["payload"]["sub"], "dev-42");
    }

    #[test]
    fn unix_timestamp_and_datetime_roundtrip() {
        let res_s = inspect_text("1700000000");
        assert!(res_s.insights.iter().any(|i| i.kind == "timestamp"));
        assert!(res_s.transforms.iter().any(|t| t.id == "timestamp_utc" && t.output == "2023-11-14T22:13:20Z"));

        let res_ms = inspect_text("1700000000123");
        assert!(res_ms.transforms.iter().any(|t| t.id == "timestamp_utc" && t.output == "2023-11-14T22:13:20.123Z"));

        let res_dt = inspect_text("2023-11-14T22:13:20Z");
        assert!(res_dt.insights.iter().any(|i| i.kind == "datetime"));
        assert!(res_dt.transforms.iter().any(|t| t.id == "datetime_unix_s" && t.output == "1700000000"));
    }

    #[test]
    fn json_pretty_minify_and_unescape() {
        let compact = r#"{"a":1,"b":[2,3]}"#;
        let res = inspect_text(compact);
        assert!(res.transforms.iter().any(|t| t.id == "json_pretty"));
        assert!(!res.transforms.iter().any(|t| t.id == "json_minify"));

        let escaped = r#"{\"user\":\"alice\",\"ok\":true}"#;
        let res_esc = inspect_text(escaped);
        assert!(res_esc.insights.iter().any(|i| i.kind == "json_escaped"));
        let tf = res_esc.transforms.iter().find(|t| t.id == "json_unescape").unwrap();
        let parsed: Value = serde_json::from_str(&tf.output).unwrap();
        assert_eq!(parsed["user"], "alice");
    }

    #[test]
    fn url_decode_and_query_json() {
        let url = "https://api.example.com/search?q=%E4%B8%AD%E6%96%87&tag=a&tag=b";
        let res = inspect_text(url);
        assert!(res.transforms.iter().any(|t| t.id == "url_decode" && t.output.contains("中文")));
        let q = res.transforms.iter().find(|t| t.id == "url_query_json").unwrap();
        let parsed: Value = serde_json::from_str(&q.output).unwrap();
        assert_eq!(parsed["q"], "中文");
        assert_eq!(parsed["tag"][0], "a");
        assert_eq!(parsed["tag"][1], "b");
    }

    #[test]
    fn base64_decode_and_encode() {
        let b64 = STANDARD.encode("hello pinclip dev");
        let res = inspect_text(&b64);
        assert!(res.insights.iter().any(|i| i.kind == "base64"));
        assert!(res.transforms.iter().any(|t| t.id == "base64_decode" && t.output == "hello pinclip dev"));
    }

    #[test]
    fn secret_redaction_masks_tokens_emails_and_ips() {
        let log = "Authorization: Bearer abcdef1234567890 token=mysecret999 sk-1234567890abcdef1234 dev@example.com 10.20.30.40 127.0.0.1";
        let redacted = redact_secrets(log).expect("should redact");
        assert!(redacted.contains("Bearer ***"));
        assert!(redacted.contains("token=***"));
        assert!(redacted.contains("sk-***"));
        assert!(redacted.contains("***@example.com"));
        assert!(redacted.contains("***.***.***.***"));
        assert!(redacted.contains("127.0.0.1"));
        assert!(!redacted.contains("mysecret999"));
        assert!(!redacted.contains("abcdef1234567890"));
    }

    #[test]
    fn contains_secret_material_detects_keys_without_false_positives() {
        assert!(contains_secret_material("sk-1234567890abcdef1234"));
        assert!(contains_secret_material("ghp_1234567890abcdef123456"));
        assert!(contains_secret_material("Authorization: Bearer abcdef1234567890"));
        assert!(contains_secret_material("DB_PASSWORD=super_secret_pw"));
        assert!(contains_secret_material(
            "-----BEGIN OPENSSH PRIVATE KEY-----\nabc123\n-----END OPENSSH PRIVATE KEY-----"
        ));
        assert!(contains_secret_material(
            "-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----\n-----BEGIN PRIVATE KEY-----\nxyz\n-----END PRIVATE KEY-----"
        ));

        // Multibyte UTF-8 right after -----BEGIN must never panic
        assert!(!contains_secret_material(
            "-----BEGIN 这是一段非常长的中文说明文本用于验证多字节字符截断边界绝对不会触发崩溃问题"
        ));

        // Non-secrets / placeholders should NOT be dropped
        assert!(!contains_secret_material("dev@example.com"));
        assert!(!contains_secret_material("10.20.30.40"));
        assert!(!contains_secret_material("https://example.com/docs/api"));
        assert!(!contains_secret_material("api_key=YOUR_API_KEY"));
        assert!(!contains_secret_material("password=***"));
        assert!(!contains_secret_material("token=${API_TOKEN}"));
        let long_log = "é".repeat(MAX_REDACT_BYTES) + "\nDB_PASSWORD=synthetic-test-password";
        assert!(contains_secret_material(&long_log));
    }

    #[test]
    fn identifier_cases_from_phrase_and_camel() {
        let vars = generate_identifier_cases("Order timeout auto cancel");
        assert_eq!(vars.len(), 5);
        assert_eq!(vars[0], IdentifierVariant { style: "camel".into(), value: "orderTimeoutAutoCancel".into() });
        assert_eq!(vars[1], IdentifierVariant { style: "snake".into(), value: "order_timeout_auto_cancel".into() });
        assert_eq!(vars[2], IdentifierVariant { style: "pascal".into(), value: "OrderTimeoutAutoCancel".into() });
        assert_eq!(vars[3], IdentifierVariant { style: "kebab".into(), value: "order-timeout-auto-cancel".into() });
        assert_eq!(vars[4], IdentifierVariant { style: "upper_snake".into(), value: "ORDER_TIMEOUT_AUTO_CANCEL".into() });

        let acronym = generate_identifier_cases("HTTPServerConfig");
        assert_eq!(acronym[1].value, "http_server_config");

        // CJK should return empty
        assert!(generate_identifier_cases("订单超时").is_empty());
        // Multi-line should return empty
        assert!(generate_identifier_cases("hello\nworld").is_empty());
    }

    #[test]
    fn curl_detection_parses_and_redacts_secrets() {
        let cmd = "curl -X POST 'https://api.example.com/v1/orders?debug=1' \\\n  -H 'Authorization: Bearer super_secret_token_12345' \\\n  -H 'Cookie: sid=xyz123456' \\\n  -H 'Content-Type: application/json' \\\n  --data-raw '{\"amount\":99,\"api_key\":\"sk-1234567890abcdef\"}'";
        let res = inspect_text(cmd);
        assert!(res
            .insights
            .iter()
            .any(|i| i.kind == "curl" && i.value.starts_with("POST api.example.com/v1/orders")));

        let summary = res
            .transforms
            .iter()
            .find(|t| t.id == "curl_summary")
            .expect("curl_summary missing");
        let parsed: Value = serde_json::from_str(&summary.output).unwrap();
        assert_eq!(parsed["method"], "POST");
        assert_eq!(parsed["query"]["debug"], "1");
        assert_eq!(parsed["body"]["amount"], 99);

        let redacted = res
            .transforms
            .iter()
            .find(|t| t.id == "curl_redact")
            .expect("curl_redact missing");
        assert!(redacted.output.contains("Authorization: Bearer <REDACTED>"));
        assert!(redacted.output.contains("Cookie: <REDACTED>"));
        assert!(!redacted.output.contains("super_secret_token_12345"));
        assert!(!redacted.output.contains("xyz123456"));
        assert!(!redacted.output.contains("sk-1234567890abcdef"));
    }

    #[test]
    fn cron_detection_explains_and_computes_next_runs() {
        let res = inspect_text("*/15 9-18 * * 1-5");
        assert!(res
            .insights
            .iter()
            .any(|i| i.kind == "cron" && i.value.contains("(+4)")));
        let tf = res
            .transforms
            .iter()
            .find(|t| t.id == "cron_schedule")
            .expect("cron_schedule missing");
        assert!(tf.output.contains("1. "));
        assert!(tf.output.contains("5. "));

        let res6 = inspect_text("0 */10 * * * ?");
        assert!(res6.insights.iter().any(|i| i.kind == "cron"));

        // Plain prose or bare 5 numbers should NOT trigger cron
        assert!(!inspect_text("1 2 3 4 5")
            .insights
            .iter()
            .any(|i| i.kind == "cron"));
        assert!(!inspect_text("one two three four five")
            .insights
            .iter()
            .any(|i| i.kind == "cron"));
    }

    #[test]
    fn curl_keeps_get_and_redacts_authority_and_nested_values() {
        let inspect = |s: &str, id: &str| {
            inspect_text(s)
                .transforms
                .into_iter()
                .find(|t| t.id == id)
                .unwrap()
                .output
        };
        let get = "curl -G -d 'q=test' --data-urlencode 'token=abc' 'https://alice:demo@localhost:8443/orders?%74oken=xyz'";
        let safe = inspect(get, "curl_redact");
        assert!(safe.starts_with("curl -G 'https://localhost:8443/orders?%74oken=***'"));
        assert!(safe.contains("--data-urlencode 'token=***'"));
        assert_eq!(
            redact_curl_body("--data-urlencode", "password=a&b"),
            "password=***"
        );
        assert_eq!(redact_curl_body("-F", "password=a&b"), "password=***");
        assert_eq!(
            redact_curl_body("-d", "password=private&k=v"),
            "password=***&k=v"
        );
        let summary: Value = serde_json::from_str(&inspect(get, "curl_summary")).unwrap();
        assert_eq!(summary["query"]["q"], "test");
        assert!(summary.get("body").is_none());
        for body in [
            r#"{"nested":[{"password":"a\"private"}]}"#.to_owned(),
            "{\"password\":\n\"private\"}".into(),
            "password=private&data=".to_owned() + &"x".repeat(MAX_REDACT_BYTES),
            "{\"password\":\"private\"".into(),
        ] {
            let cmd =
                format!("curl -X 'custom method' https://example.org -H 'Cookie: sid' -d '{body}'");
            let safe = inspect(&cmd, "curl_redact");
            assert!(!safe.contains("private"));
            assert!(safe.contains("-X 'custom method'"));
        }
    }

    #[test]
    fn cron_sparse_schedules_return_five_dates() {
        let now = Local.with_ymd_and_hms(2096, 3, 1, 12, 0, 0).unwrap();
        for (expr, last) in [("@yearly", 2101), ("0 0 29 2 *", 2120)] {
            let runs = next_cron_runs(&parse_cron_expression(expr).unwrap(), now, 5);
            assert_eq!(runs.len(), 5);
            assert_eq!(runs[4].year(), last);
        }
    }
}
