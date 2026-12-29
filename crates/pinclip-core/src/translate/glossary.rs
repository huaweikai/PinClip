use serde::{Deserialize, Serialize};

use super::TranslateManager;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GlossaryEntry {
    pub source: String,
    #[serde(default)]
    pub target: String,
}

impl TranslateManager {
    pub fn list_glossary(&self) -> Vec<GlossaryEntry> {
        self.registry
            .read()
            .map(|r| r.state.glossary.clone())
            .unwrap_or_default()
    }

    pub fn save_glossary(&self, entries: Vec<GlossaryEntry>) -> Result<Vec<GlossaryEntry>, String> {
        let mut cleaned: Vec<GlossaryEntry> = Vec::new();
        let mut seen: Vec<String> = Vec::new();
        for item in entries {
            let source = item.source.trim().to_string();
            if source.is_empty() {
                continue;
            }
            let target = item.target.trim().to_string();
            let dedup_key = if source.is_ascii() {
                source.to_ascii_lowercase()
            } else {
                source.clone()
            };
            if seen.contains(&dedup_key) {
                continue;
            }
            seen.push(dedup_key);
            cleaned.push(GlossaryEntry { source, target });
            if cleaned.len() >= 500 {
                break;
            }
        }
        {
            let mut reg = self
                .registry
                .write()
                .map_err(|_| "Plugin registry lock poisoned")?;
            reg.state.glossary = cleaned.clone();
        }
        self.persist_current_state()?;
        Ok(cleaned)
    }
}

/// Returns glossary entries whose `source` actually appears in `text` (longest first).
pub fn matched_glossary_entries(text: &str, entries: &[GlossaryEntry]) -> Vec<GlossaryEntry> {
    if text.is_empty() || entries.is_empty() {
        return Vec::new();
    }
    let mut sorted: Vec<GlossaryEntry> = entries
        .iter()
        .filter(|e| !e.source.trim().is_empty())
        .cloned()
        .collect();
    sorted.sort_by_key(|e| std::cmp::Reverse(e.source.chars().count()));
    sorted
        .into_iter()
        .filter(|entry| find_glossary_match(text, &entry.source).is_some())
        .collect()
}

fn find_glossary_match(haystack: &str, needle: &str) -> Option<(usize, usize)> {
    if needle.is_empty() {
        return None;
    }
    let ascii_word = needle
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == ' ');
    if ascii_word {
        let lower_hay = haystack.to_ascii_lowercase();
        let lower_needle = needle.to_ascii_lowercase();
        let mut search_from = 0usize;
        while let Some(rel) = lower_hay[search_from..].find(&lower_needle) {
            let start = search_from + rel;
            let end = start + lower_needle.len();
            let left_ok = haystack[..start]
                .chars()
                .next_back()
                .map(|c| !c.is_ascii_alphanumeric())
                .unwrap_or(true);
            let right_ok = haystack[end..]
                .chars()
                .next()
                .map(|c| !c.is_ascii_alphanumeric())
                .unwrap_or(true);
            if left_ok && right_ok {
                return Some((start, end));
            }
            search_from = start + 1;
            while search_from < lower_hay.len() && !lower_hay.is_char_boundary(search_from) {
                search_from += 1;
            }
        }
        None
    } else {
        haystack
            .find(needle)
            .map(|start| (start, start + needle.len()))
    }
}

/// Replaces matched glossary terms with machine-translation-safe tokens (`PCG9001`, etc.)
/// so traditional MT engines preserve product names or fixed translations verbatim.
pub fn protect_glossary_terms(
    text: &str,
    entries: &[GlossaryEntry],
) -> (String, Vec<(String, String)>) {
    let mut result = text.to_string();
    let mut mappings: Vec<(String, String)> = Vec::new();
    let mut counter = 1usize;

    for entry in entries {
        let replacement = if entry.target.trim().is_empty() {
            entry.source.clone()
        } else {
            entry.target.trim().to_string()
        };
        let mut token = format!("PCG{:04}", 9000 + counter);
        let lower_result = result.to_ascii_lowercase();
        while lower_result.contains(&token.to_ascii_lowercase()) {
            counter += 1;
            token = format!("PCG{:04}", 9000 + counter);
        }

        let mut replaced_any = false;
        let mut rebuilt = String::with_capacity(result.len());
        let mut cursor = 0usize;
        while cursor < result.len() {
            if let Some((rel_start, rel_end)) =
                find_glossary_match(&result[cursor..], &entry.source)
            {
                rebuilt.push_str(&result[cursor..cursor + rel_start]);
                rebuilt.push_str(&token);
                cursor += rel_end;
                replaced_any = true;
            } else {
                rebuilt.push_str(&result[cursor..]);
                break;
            }
        }
        if replaced_any {
            result = rebuilt;
            mappings.push((token, replacement));
            counter += 1;
        }
    }

    (result, mappings)
}

/// Restores glossary placeholder tokens (case-insensitively) back to their target terms.
pub fn restore_glossary_terms(text: &str, mappings: &[(String, String)]) -> String {
    let mut out = text.to_string();
    for (token, replacement) in mappings {
        let lower_token = token.to_ascii_lowercase();
        let mut rebuilt = String::with_capacity(out.len());
        let mut cursor = 0usize;
        let lower_out = out.to_ascii_lowercase();
        while cursor < out.len() {
            if let Some(rel) = lower_out[cursor..].find(&lower_token) {
                let start = cursor + rel;
                let end = start + token.len();
                rebuilt.push_str(&out[cursor..start]);
                rebuilt.push_str(replacement);
                cursor = end;
            } else {
                rebuilt.push_str(&out[cursor..]);
                break;
            }
        }
        out = rebuilt;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn glossary_protects_restores_and_persists() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_glossary_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mgr = TranslateManager::new(&dir).unwrap();
        let saved = mgr
            .save_glossary(vec![
                GlossaryEntry {
                    source: "PinClip".to_string(),
                    target: "".to_string(),
                },
                GlossaryEntry {
                    source: "Prompt".to_string(),
                    target: "提示词".to_string(),
                },
                GlossaryEntry {
                    source: "go".to_string(),
                    target: "Go语言".to_string(),
                },
            ])
            .unwrap();
        assert_eq!(saved.len(), 3);
        assert_eq!(mgr.list_glossary().len(), 3);

        // Word-boundary check: "good" must NOT match "go", while "PinClip" and "prompt" match.
        let src = "PinClip has a good prompt editor";
        let matched = matched_glossary_entries(src, &saved);
        assert_eq!(matched.len(), 2);

        let (protected, map) = protect_glossary_terms(src, &matched);
        assert!(!protected.contains("PinClip"));
        assert!(!protected.to_ascii_lowercase().contains("prompt"));
        assert!(protected.contains("good"));

        // Simulate MT engine lowercasing placeholder tokens.
        let simulated_mt = protected.replace("PCG", "pcg");
        let restored = restore_glossary_terms(&simulated_mt, &map);
        assert!(restored.contains("PinClip"));
        assert!(restored.contains("提示词"));
        assert!(restored.contains("good"));

        let _ = fs::remove_dir_all(dir);
    }
}
