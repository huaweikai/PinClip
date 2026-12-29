use std::collections::hash_map::RandomState;
use std::collections::HashSet;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::Local;
use sha2::{Digest, Sha256};

static UUID_SEQ: AtomicU64 = AtomicU64::new(1);

/// Returns true if `text` contains any supported dynamic snippet placeholder
/// (`{{date}}`, `{{time}}`, `{{datetime}}`, `{{uuid}}`, case-insensitive).
pub fn contains_placeholders(text: &str) -> bool {
    if !text.contains("{{") || !text.contains("}}") {
        return false;
    }
    let lower = text.to_ascii_lowercase();
    lower.contains("{{date}}")
        || lower.contains("{{time}}")
        || lower.contains("{{datetime}}")
        || lower.contains("{{uuid}}")
}

/// Expands supported dynamic placeholders at paste time without mutating the stored template.
pub fn expand_placeholders(text: &str) -> String {
    if !contains_placeholders(text) {
        return text.to_string();
    }

    let now = Local::now();
    let date_str = now.format("%Y-%m-%d").to_string();
    let time_str = now.format("%H:%M:%S").to_string();
    let datetime_str = now.format("%Y-%m-%d %H:%M:%S").to_string();

    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len() + 32);
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i] == b'{' && i + 1 < bytes.len() && bytes[i + 1] == b'{' {
            if let Some(rel_end) = text[i + 2..].find("}}") {
                let end = i + 2 + rel_end;
                let token = text[i + 2..end].trim();
                let replacement: Option<String> = match token.to_ascii_lowercase().as_str() {
                    "date" => Some(date_str.clone()),
                    "time" => Some(time_str.clone()),
                    "datetime" => Some(datetime_str.clone()),
                    "uuid" => Some(generate_uuid_v4()),
                    _ => None,
                };
                if let Some(val) = replacement {
                    out.push_str(&val);
                    i = end + 2;
                    continue;
                }
            }
        }
        let ch = text[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

/// Extracts deduplicated `#tag` labels from a snippet note (preserving original casing, max 8).
pub fn extract_tags(note: &str) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut tags = Vec::new();
    for token in note.split_whitespace() {
        let Some(raw) = token.strip_prefix('#') else {
            continue;
        };
        let cleaned = raw.trim_matches(|c: char| matches!(c, ',' | '.' | ';' | ':' | '，' | '。' | '、' | ')' | ']' | '}'));
        if cleaned.is_empty() || cleaned.chars().count() > 24 {
            continue;
        }
        let key = cleaned.to_lowercase();
        if seen.insert(key) {
            tags.push(cleaned.to_string());
            if tags.len() >= 8 {
                break;
            }
        }
    }
    tags
}

/// Formats file paths as shell-escaped text ready to paste into a terminal or editor.
pub fn format_escaped_file_paths(paths: &[String]) -> String {
    paths
        .iter()
        .map(|p| escape_single_path(p))
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(target_os = "windows")]
fn escape_single_path(path: &str) -> String {
    if path.contains([' ', '\t', '"']) {
        format!("\"{}\"", path.replace('"', "\\\""))
    } else {
        path.to_string()
    }
}

#[cfg(not(target_os = "windows"))]
fn escape_single_path(path: &str) -> String {
    if path.is_empty() {
        return "''".to_string();
    }
    let needs_quote = path.bytes().any(|b| {
        !(b.is_ascii_alphanumeric() || matches!(b, b'/' | b'.' | b'_' | b'-' | b'+' | b':' | b'@'))
    });
    if !needs_quote {
        return path.to_string();
    }
    format!("'{}'", path.replace('\'', "'\\''"))
}

fn generate_uuid_v4() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seq = UUID_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let r1 = RandomState::new().build_hasher().finish();
    let r2 = RandomState::new().build_hasher().finish();

    let mut hasher = Sha256::new();
    hasher.update(nanos.to_le_bytes());
    hasher.update(seq.to_le_bytes());
    hasher.update(pid.to_le_bytes());
    hasher.update(r1.to_le_bytes());
    hasher.update(r2.to_le_bytes());
    let digest = hasher.finalize();

    let mut b = [0u8; 16];
    b.copy_from_slice(&digest[..16]);
    b[6] = (b[6] & 0x0f) | 0x40; // version 4
    b[8] = (b[8] & 0x3f) | 0x80; // RFC 4122 variant

    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expands_date_time_datetime_and_unique_uuids() {
        let tpl = "【{{date}}】{{time}} / {{DATETIME}} id={{uuid}} id2={{uuid}} {{unknown}}";
        assert!(contains_placeholders(tpl));
        let out = expand_placeholders(tpl);
        assert!(!out.contains("{{date}}"));
        assert!(!out.contains("{{time}}"));
        assert!(!out.contains("{{DATETIME}}"));
        assert!(!out.contains("{{uuid}}"));
        assert!(out.contains("{{unknown}}"));

        let parts: Vec<&str> = out.split_whitespace().collect();
        let u1 = parts.iter().find(|s| s.starts_with("id=")).unwrap().trim_start_matches("id=");
        let u2 = parts.iter().find(|s| s.starts_with("id2=")).unwrap().trim_start_matches("id2=");
        assert_eq!(u1.len(), 36);
        assert_eq!(u2.len(), 36);
        assert_ne!(u1, u2);
        assert_eq!(&u1[14..15], "4");
    }

    #[test]
    fn extracts_deduplicated_tags_from_note() {
        let tags = extract_tags("查订单模板 #sql #常用 #SQL #prod,");
        assert_eq!(tags, vec!["sql", "常用", "prod"]);
    }

    #[test]
    fn escapes_file_paths_cleanly() {
        let paths = vec![
            "/Users/alice/report.pdf".to_string(),
            "/Users/alice/my doc's/a b.png".to_string(),
        ];
        let escaped = format_escaped_file_paths(&paths);
        #[cfg(target_os = "windows")]
        assert_eq!(
            escaped,
            r#"/Users/alice/report.pdf "/Users/alice/my doc's/a b.png""#
        );
        #[cfg(not(target_os = "windows"))]
        assert_eq!(
            escaped,
            "/Users/alice/report.pdf '/Users/alice/my doc'\\''s/a b.png'"
        );
    }
}
