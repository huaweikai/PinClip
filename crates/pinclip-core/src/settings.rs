use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};

use serde::{Deserialize, Serialize};

fn default_auto() -> String {
    "auto".to_string()
}

fn default_full() -> String {
    "full".to_string()
}

fn default_true() -> bool {
    true
}

fn default_max_items() -> u32 {
    500
}

fn default_retention_days() -> u32 {
    30
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardSettings {
    /// Skip passwords / concealed clipboard items from password managers (1Password, Bitwarden, Keychain, etc.).
    #[serde(default = "default_true")]
    pub ignore_concealed: bool,
    /// Skip clipboard text matching high-confidence secret patterns (API keys, private keys, Bearer tokens, secret KV pairs).
    #[serde(default)]
    pub ignore_secrets: bool,
    /// App names, bundle IDs (macOS), or executable names/paths (Windows) whose copies are never recorded.
    #[serde(default)]
    pub ignored_apps: Vec<String>,
    /// Extract local OCR text in the background for copied images so screenshots can be searched by text.
    #[serde(default)]
    pub index_image_ocr: bool,
    /// Maximum unpinned items to retain (0 = unlimited).
    #[serde(default = "default_max_items")]
    pub max_items: u32,
    /// Maximum retention window in days for unpinned items (0 = forever).
    #[serde(default = "default_retention_days")]
    pub retention_days: u32,
}

impl Default for ClipboardSettings {
    fn default() -> Self {
        Self {
            ignore_concealed: true,
            ignore_secrets: false,
            ignored_apps: Vec::new(),
            index_image_ocr: false,
            max_items: default_max_items(),
            retention_days: default_retention_days(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppSettings {
    /// "auto" | "zh-CN" | "en"
    #[serde(default = "default_auto")]
    pub language: String,
    /// "auto" | "light" | "dark"
    #[serde(default = "default_auto")]
    pub theme: String,
    /// "full" | "simplified" | "off"
    #[serde(default = "default_full")]
    pub motion_level: String,
    /// Show aurora glow border on focused/hovered Pin windows.
    #[serde(default = "default_true")]
    pub pin_focus_glow: bool,
    /// Include face & chat/list avatar detection during one-click privacy redaction.
    #[serde(default = "default_true")]
    pub privacy_redact_avatars: bool,
    #[serde(default)]
    pub clipboard: ClipboardSettings,
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            language: "auto".to_string(),
            theme: "auto".to_string(),
            motion_level: "full".to_string(),
            pin_focus_glow: true,
            privacy_redact_avatars: true,
            clipboard: ClipboardSettings::default(),
        }
    }
}

pub struct AppSettingsManager {
    config_path: PathBuf,
    settings: RwLock<AppSettings>,
}

impl AppSettingsManager {
    pub fn new(data_dir: &Path) -> Result<Arc<Self>, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let config_path = data_dir.join("app_settings.json");

        let mut settings = if config_path.exists() {
            fs::read_to_string(&config_path)
                .ok()
                .and_then(|s| serde_json::from_str::<AppSettings>(&s).ok())
                .unwrap_or_default()
        } else {
            AppSettings::default()
        };

        if !is_supported_language(&settings.language) {
            settings.language = "auto".to_string();
        }
        if !is_supported_theme(&settings.theme) {
            settings.theme = "auto".to_string();
        }
        if !is_supported_motion_level(&settings.motion_level) {
            settings.motion_level = "full".to_string();
        }
        settings.clipboard.ignored_apps = sanitize_ignored_apps(settings.clipboard.ignored_apps);

        Ok(Arc::new(Self {
            config_path,
            settings: RwLock::new(settings),
        }))
    }

    pub fn get_all(&self) -> AppSettings {
        self.settings
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn get_language(&self) -> String {
        self.settings
            .read()
            .map(|g| g.language.clone())
            .unwrap_or_else(|_| "auto".to_string())
    }

    pub fn get_theme(&self) -> String {
        self.settings
            .read()
            .map(|g| g.theme.clone())
            .unwrap_or_else(|_| "auto".to_string())
    }

    pub fn resolved_locale(&self) -> &'static str {
        resolve_locale(&self.get_language())
    }

    pub fn set_language(&self, language: &str) -> Result<String, String> {
        let normalized = normalize_language(language)?;
        let mut next = self.get_all();
        next.language = normalized.to_string();
        self.persist(next)?;
        Ok(normalized.to_string())
    }

    pub fn set_theme(&self, theme: &str) -> Result<String, String> {
        let normalized = normalize_theme(theme)?;
        let mut next = self.get_all();
        next.theme = normalized.to_string();
        self.persist(next)?;
        Ok(normalized.to_string())
    }

    pub fn set_motion_level(&self, motion_level: &str) -> Result<String, String> {
        let normalized = normalize_motion_level(motion_level)?;
        let mut next = self.get_all();
        next.motion_level = normalized.to_string();
        self.persist(next)?;
        Ok(normalized.to_string())
    }

    pub fn set_pin_focus_glow(&self, enabled: bool) -> Result<bool, String> {
        let mut next = self.get_all();
        next.pin_focus_glow = enabled;
        self.persist(next)?;
        Ok(enabled)
    }

    pub fn set_privacy_redact_avatars(&self, enabled: bool) -> Result<bool, String> {
        let mut next = self.get_all();
        next.privacy_redact_avatars = enabled;
        self.persist(next)?;
        Ok(enabled)
    }

    pub fn get_clipboard_settings(&self) -> ClipboardSettings {
        self.settings
            .read()
            .map(|g| g.clipboard.clone())
            .unwrap_or_default()
    }

    pub fn set_clipboard_settings(
        &self,
        mut clipboard: ClipboardSettings,
    ) -> Result<ClipboardSettings, String> {
        clipboard.max_items = clipboard.max_items.min(50_000);
        clipboard.retention_days = clipboard.retention_days.min(3650);
        clipboard.ignored_apps = sanitize_ignored_apps(clipboard.ignored_apps);
        let mut next = self.get_all();
        next.clipboard = clipboard.clone();
        self.persist(next)?;
        Ok(clipboard)
    }

    /// Reloads settings from `app_settings.json` (used after restoring a backup).
    pub fn reload_from_disk(&self) -> Result<AppSettings, String> {
        let raw = fs::read_to_string(&self.config_path)
            .map_err(|e| format!("Failed to read app settings: {e}"))?;
        let mut settings: AppSettings = serde_json::from_str(&raw)
            .map_err(|e| format!("Invalid app settings file: {e}"))?;
        if !is_supported_language(&settings.language) {
            settings.language = "auto".to_string();
        }
        if !is_supported_theme(&settings.theme) {
            settings.theme = "auto".to_string();
        }
        if !is_supported_motion_level(&settings.motion_level) {
            settings.motion_level = "full".to_string();
        }
        settings.clipboard.ignored_apps = sanitize_ignored_apps(settings.clipboard.ignored_apps);
        if let Ok(mut guard) = self.settings.write() {
            *guard = settings.clone();
        }
        Ok(settings)
    }

    fn persist(&self, next: AppSettings) -> Result<(), String> {
        let json = serde_json::to_string_pretty(&next)
            .map_err(|e| format!("Failed to serialize app settings: {e}"))?;
        fs::write(&self.config_path, json)
            .map_err(|e| format!("Failed to save app settings: {e}"))?;
        if let Ok(mut guard) = self.settings.write() {
            *guard = next;
        }
        Ok(())
    }
}

pub fn sanitize_ignored_apps(apps: Vec<String>) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for raw in apps {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let key = trimmed.to_ascii_lowercase();
        if seen.insert(key) {
            out.push(trimmed.to_string());
            if out.len() >= 200 {
                break;
            }
        }
    }
    out
}

fn is_supported_language(lang: &str) -> bool {
    matches!(lang, "auto" | "zh-CN" | "en")
}

fn is_supported_theme(theme: &str) -> bool {
    matches!(theme, "auto" | "light" | "dark")
}

fn is_supported_motion_level(level: &str) -> bool {
    matches!(level, "full" | "simplified" | "off")
}

pub fn normalize_language(lang: &str) -> Result<&'static str, String> {
    match lang.trim() {
        "auto" => Ok("auto"),
        "zh-CN" | "zh" | "zh-Hans" => Ok("zh-CN"),
        "en" | "en-US" | "en-GB" => Ok("en"),
        other => Err(format!("Unsupported language: {other}")),
    }
}

pub fn normalize_theme(theme: &str) -> Result<&'static str, String> {
    match theme.trim() {
        "auto" | "system" => Ok("auto"),
        "light" => Ok("light"),
        "dark" => Ok("dark"),
        other => Err(format!("Unsupported theme: {other}")),
    }
}

pub fn normalize_motion_level(level: &str) -> Result<&'static str, String> {
    match level.trim().to_ascii_lowercase().as_str() {
        "full" => Ok("full"),
        "simplified" | "reduced" => Ok("simplified"),
        "off" | "none" => Ok("off"),
        other => Err(format!("Unsupported motion level: {other}")),
    }
}

pub fn resolve_locale(setting: &str) -> &'static str {
    match setting {
        "zh-CN" => "zh-CN",
        "en" => "en",
        _ => {
            let sys = detect_system_locale().to_lowercase();
            if sys.starts_with("zh") {
                "zh-CN"
            } else {
                "en"
            }
        }
    }
}

#[cfg(target_os = "macos")]
fn detect_system_locale() -> String {
    use std::ffi::CStr;

    extern "C" {
        fn pinclip_core_system_locale() -> *mut std::ffi::c_char;
        fn pinclip_core_free_cstr(ptr: *mut std::ffi::c_char);
    }

    unsafe {
        let ptr = pinclip_core_system_locale();
        if !ptr.is_null() {
            let s = CStr::from_ptr(ptr).to_string_lossy().to_string();
            pinclip_core_free_cstr(ptr);
            if !s.is_empty() {
                return s;
            }
        }
    }
    std::env::var("LC_ALL")
        .or_else(|_| std::env::var("LANG"))
        .unwrap_or_else(|_| "en".to_string())
}

#[cfg(target_os = "windows")]
fn detect_system_locale() -> String {
    #[link(name = "kernel32")]
    extern "system" {
        fn GetUserDefaultLocaleName(lp_locale_name: *mut u16, cch_locale_name: i32) -> i32;
    }

    let mut buf = [0u16; 85];
    let len = unsafe { GetUserDefaultLocaleName(buf.as_mut_ptr(), buf.len() as i32) };
    if len > 1 {
        return String::from_utf16_lossy(&buf[..(len as usize - 1)]);
    }
    "en".to_string()
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn detect_system_locale() -> String {
    std::env::var("LC_ALL")
        .or_else(|_| std::env::var("LANG"))
        .unwrap_or_else(|_| "en".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_and_resolves_languages_and_themes() {
        assert_eq!(normalize_language("auto").unwrap(), "auto");
        assert_eq!(normalize_language("zh-CN").unwrap(), "zh-CN");
        assert_eq!(normalize_language("en").unwrap(), "en");
        assert!(normalize_language("invalid").is_err());
        assert_eq!(resolve_locale("zh-CN"), "zh-CN");
        assert_eq!(resolve_locale("en"), "en");

        assert_eq!(normalize_theme("auto").unwrap(), "auto");
        assert_eq!(normalize_theme("light").unwrap(), "light");
        assert_eq!(normalize_theme("dark").unwrap(), "dark");
        assert!(normalize_theme("neon").is_err());

        assert_eq!(normalize_motion_level("full").unwrap(), "full");
        assert_eq!(normalize_motion_level("simplified").unwrap(), "simplified");
        assert_eq!(normalize_motion_level("off").unwrap(), "off");
        assert!(normalize_motion_level("warp").is_err());
    }

    #[test]
    fn sanitizes_ignored_apps_and_deserializes_legacy_clipboard_settings() {
        let legacy: ClipboardSettings =
            serde_json::from_str(r#"{"ignore_concealed":true,"max_items":200,"retention_days":7}"#)
                .unwrap();
        assert!(!legacy.ignore_secrets);
        assert!(!legacy.index_image_ocr);
        assert!(legacy.ignored_apps.is_empty());

        let cleaned = sanitize_ignored_apps(vec![
            "  com.apple.Terminal ".to_string(),
            "".to_string(),
            "COM.APPLE.TERMINAL".to_string(),
            "WeChat".to_string(),
        ]);
        assert_eq!(cleaned, vec!["com.apple.Terminal", "WeChat"]);
    }
}
