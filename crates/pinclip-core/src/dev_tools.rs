use base64::engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD};
use base64::Engine;
use chrono::{DateTime, Local, NaiveDate, NaiveDateTime, TimeZone, Utc};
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

    // 2. Unix timestamp (10s / 13ms)
    let is_timestamp = if !is_jwt {
        try_inspect_timestamp(trimmed, &mut insights, &mut transforms)
    } else {
        false
    };

    // 3. Datetime -> Unix timestamp
    if !is_jwt && !is_timestamp {
        try_inspect_datetime(trimmed, &mut insights, &mut transforms);
    }

    // 4. JSON (object/array or escaped JSON string)
    let is_json = if !is_jwt && !is_timestamp {
        try_inspect_json(trimmed, &mut insights, &mut transforms)
    } else {
        false
    };

    // 5. URL query parsing & percent decode/encode
    if !is_jwt && !is_timestamp {
        try_inspect_url(trimmed, &mut insights, &mut transforms);
    }

    // 6. Base64 decode (only if not JWT/timestamp/JSON)
    if !is_jwt && !is_timestamp && !is_json {
        try_inspect_base64_decode(trimmed, &mut insights, &mut transforms);
    }

    // 7. Secret / PII redaction (only emitted when patterns actually match)
    if let Some(redacted) = redact_secrets(raw) {
        if redacted != raw {
            transforms.push(DevTransform {
                id: "redact_secrets".to_string(),
                output: redacted,
            });
        }
    }

    // 8. Identifier case conversion for short single-line phrases / identifiers
    if !is_jwt && !is_timestamp && !is_json && !trimmed.starts_with("http://") && !trimmed.starts_with("https://") {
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
    if !is_json {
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
    if !is_jwt && trimmed.len() <= 16_384 {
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

/// Redacts common developer secrets (Bearer tokens, API keys, JWTs, password/token kv pairs,
/// emails, and non-loopback IPv4 addresses) without requiring regex dependencies.
pub fn redact_secrets(input: &str) -> Option<String> {
    if input.trim().is_empty() || input.len() > 200_000 {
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

fn redact_sensitive_kv(input: &str, changed: &mut bool) -> String {
    const KEYS: &[&str] = &[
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
    let lower = input.to_ascii_lowercase();
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        let prev_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
        let mut matched = false;
        if prev_ok {
            for &key in KEYS {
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
}
