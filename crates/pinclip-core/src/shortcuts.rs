use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};

use serde::{Deserialize, Serialize};

fn default_pin_clipboard() -> String {
    "Alt+P".to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShortcutConfig {
    pub clipboard: String,
    pub screenshot: String,
    pub translate: String,
    #[serde(default = "default_pin_clipboard")]
    pub pin_clipboard: String,
}

impl Default for ShortcutConfig {
    fn default() -> Self {
        Self {
            clipboard: "Alt+V".to_string(),
            screenshot: "Alt+A".to_string(),
            translate: "Alt+T".to_string(),
            pin_clipboard: default_pin_clipboard(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NormalizedShortcut {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    pub meta: bool,
    pub key: String,
}

impl NormalizedShortcut {
    pub fn parse(label: &str, raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(format!("「{label}」快捷键不能为空"));
        }

        let mut ctrl = false;
        let mut alt = false;
        let mut shift = false;
        let mut meta = false;
        let mut key: Option<String> = None;

        for part in trimmed.split('+').map(str::trim).filter(|s| !s.is_empty()) {
            match part.to_ascii_lowercase().as_str() {
                "ctrl" | "control" => ctrl = true,
                "alt" | "option" | "opt" => alt = true,
                "shift" => shift = true,
                "cmd" | "command" | "super" | "meta" | "win" => meta = true,
                "cmdorctrl" | "commandorcontrol" => {
                    #[cfg(target_os = "macos")]
                    {
                        meta = true;
                    }
                    #[cfg(not(target_os = "macos"))]
                    {
                        ctrl = true;
                    }
                }
                other => {
                    if key.is_some() {
                        return Err(format!("「{label}」包含多个主键 ({trimmed})"));
                    }
                    key = Some(normalize_key_token(other)?);
                }
            }
        }

        let Some(key) = key else {
            return Err(format!("「{label}」缺少主键 ({trimmed})"));
        };

        if !(ctrl || alt || shift || meta) {
            return Err(format!(
                "「{label}」必须包含至少一个修饰键（如 Alt / Option / Cmd / Ctrl / Shift）"
            ));
        }

        Ok(Self {
            ctrl,
            alt,
            shift,
            meta,
            key,
        })
    }

    pub fn canonical_string(&self) -> String {
        let mut parts = Vec::new();
        if self.ctrl {
            parts.push("Ctrl".to_string());
        }
        if self.alt {
            parts.push("Alt".to_string());
        }
        if self.shift {
            parts.push("Shift".to_string());
        }
        if self.meta {
            parts.push("Super".to_string());
        }
        parts.push(self.key.clone());
        parts.join("+")
    }
}

fn normalize_key_token(token: &str) -> Result<String, String> {
    if token.len() == 1 {
        let ch = token.chars().next().unwrap();
        if ch.is_ascii_alphanumeric() {
            return Ok(ch.to_ascii_uppercase().to_string());
        }
    }

    if let Some(rest) = token.strip_prefix('f') {
        if let Ok(num) = rest.parse::<u8>() {
            if (1..=24).contains(&num) {
                return Ok(format!("F{num}"));
            }
        }
    }

    let mapped = match token {
        "space" => "Space",
        "tab" => "Tab",
        "enter" | "return" => "Enter",
        "backspace" => "Backspace",
        "delete" | "del" => "Delete",
        "insert" | "ins" => "Insert",
        "home" => "Home",
        "end" => "End",
        "pageup" => "PageUp",
        "pagedown" => "PageDown",
        "up" | "arrowup" => "Up",
        "down" | "arrowdown" => "Down",
        "left" | "arrowleft" => "Left",
        "right" | "arrowright" => "Right",
        "minus" | "-" => "-",
        "equal" | "=" => "=",
        "bracketleft" | "[" => "[",
        "bracketright" | "]" => "]",
        "semicolon" | ";" => ";",
        "quote" | "'" => "'",
        "comma" | "," => ",",
        "period" | "." => ".",
        "slash" | "/" => "/",
        "backslash" | "\\" => "\\",
        "backquote" | "`" => "`",
        _ => return Err(format!("不支持的快捷键按键: {token}")),
    };

    Ok(mapped.to_string())
}

pub fn validate_shortcut_config(cfg: &ShortcutConfig) -> Result<ShortcutConfig, String> {
    let clipboard = NormalizedShortcut::parse("剪贴板历史", &cfg.clipboard)?;
    let translate = NormalizedShortcut::parse("划词 / 文本翻译", &cfg.translate)?;
    let screenshot = NormalizedShortcut::parse("截图 & 贴图", &cfg.screenshot)?;
    let pin_clipboard = NormalizedShortcut::parse("贴图剪贴板", &cfg.pin_clipboard)?;

    let mut seen = HashSet::new();
    for (name, sc) in [
        ("剪贴板历史", &clipboard),
        ("划词 / 文本翻译", &translate),
        ("截图 & 贴图", &screenshot),
        ("贴图剪贴板", &pin_clipboard),
    ] {
        if !seen.insert(sc) {
            return Err(format!("快捷键冲突：「{name}」与其他功能的快捷键重复"));
        }
    }

    Ok(ShortcutConfig {
        clipboard: clipboard.canonical_string(),
        screenshot: screenshot.canonical_string(),
        translate: translate.canonical_string(),
        pin_clipboard: pin_clipboard.canonical_string(),
    })
}

/// Validates a loaded config, resolving a legacy migration collision if an older `shortcuts.json`
/// lacked `pin_clipboard` and already bound `Alt+P` to another action.
pub fn migrate_and_validate_loaded(mut cfg: ShortcutConfig) -> Option<ShortcutConfig> {
    if let Ok(valid) = validate_shortcut_config(&cfg) {
        return Some(valid);
    }
    if cfg.pin_clipboard == default_pin_clipboard() {
        for fallback in ["Alt+Shift+P", "Ctrl+Alt+P", "Alt+F3"] {
            cfg.pin_clipboard = fallback.to_string();
            if let Ok(valid) = validate_shortcut_config(&cfg) {
                return Some(valid);
            }
        }
    }
    None
}

pub struct ShortcutStore {
    config_path: PathBuf,
    config: RwLock<ShortcutConfig>,
}

impl ShortcutStore {
    pub fn new(data_dir: &Path) -> Result<Arc<Self>, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let config_path = data_dir.join("shortcuts.json");

        let config = if config_path.exists() {
            fs::read_to_string(&config_path)
                .ok()
                .and_then(|s| serde_json::from_str::<ShortcutConfig>(&s).ok())
                .and_then(migrate_and_validate_loaded)
                .unwrap_or_default()
        } else {
            ShortcutConfig::default()
        };

        Ok(Arc::new(Self {
            config_path,
            config: RwLock::new(config),
        }))
    }

    pub fn get(&self) -> ShortcutConfig {
        self.config
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn update(&self, next: ShortcutConfig) -> Result<ShortcutConfig, String> {
        let canonical = validate_shortcut_config(&next)?;
        let json = serde_json::to_string_pretty(&canonical)
            .map_err(|e| format!("Failed to serialize shortcuts: {e}"))?;
        fs::write(&self.config_path, json)
            .map_err(|e| format!("Failed to save shortcuts: {e}"))?;
        if let Ok(mut guard) = self.config.write() {
            *guard = canonical.clone();
        }
        Ok(canonical)
    }

    pub fn reset(&self) -> Result<ShortcutConfig, String> {
        self.update(ShortcutConfig::default())
    }

    /// Reloads shortcuts from `shortcuts.json` (used after restoring a backup).
    pub fn reload_from_disk(&self) -> Result<ShortcutConfig, String> {
        let raw = fs::read_to_string(&self.config_path)
            .map_err(|e| format!("Failed to read shortcuts: {e}"))?;
        let parsed: ShortcutConfig = serde_json::from_str(&raw)
            .map_err(|e| format!("Invalid shortcuts file: {e}"))?;
        let canonical = migrate_and_validate_loaded(parsed)
            .ok_or_else(|| "Invalid shortcuts file".to_string())?;
        self.replace_loaded(canonical.clone());
        Ok(canonical)
    }

    pub(crate) fn replace_loaded(&self, config: ShortcutConfig) {
        if let Ok(mut guard) = self.config.write() {
            *guard = config;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_and_canonicalizes_shortcuts() {
        let cfg = ShortcutConfig {
            clipboard: "option+v".to_string(),
            screenshot: "Ctrl+Shift+a".to_string(),
            translate: "alt+f2".to_string(),
            pin_clipboard: "option+p".to_string(),
        };
        let normalized = validate_shortcut_config(&cfg).unwrap();
        assert_eq!(normalized.clipboard, "Alt+V");
        assert_eq!(normalized.screenshot, "Ctrl+Shift+A");
        assert_eq!(normalized.translate, "Alt+F2");
        assert_eq!(normalized.pin_clipboard, "Alt+P");
    }

    #[test]
    fn rejects_duplicate_and_modifierless_shortcuts() {
        let dup = ShortcutConfig {
            clipboard: "Alt+V".to_string(),
            screenshot: "Option+v".to_string(),
            translate: "Alt+T".to_string(),
            pin_clipboard: "Alt+P".to_string(),
        };
        assert!(validate_shortcut_config(&dup).is_err());

        let no_mod = ShortcutConfig {
            clipboard: "V".to_string(),
            ..ShortcutConfig::default()
        };
        assert!(validate_shortcut_config(&no_mod).is_err());
    }

    #[test]
    fn migrates_legacy_shortcuts_json_without_pin_clipboard() {
        let legacy = r#"{"clipboard":"Alt+V","screenshot":"Alt+P","translate":"Alt+T"}"#;
        let parsed: ShortcutConfig = serde_json::from_str(legacy).unwrap();
        let migrated = migrate_and_validate_loaded(parsed).unwrap();
        assert_eq!(migrated.screenshot, "Alt+P");
        assert_eq!(migrated.pin_clipboard, "Alt+Shift+P");
    }
}
