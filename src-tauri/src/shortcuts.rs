use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use std::thread;

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut};

use crate::modules::app_settings::AppSettingsManager;
use crate::modules::clipboard::{paste, ClipboardManager};
#[cfg(target_os = "macos")]
use crate::modules::pin::PinManager;
#[cfg(target_os = "macos")]
use crate::modules::screenshot;
#[cfg(not(target_os = "macos"))]
use crate::modules::screenshot::ScreenshotManager;
use crate::modules::translate::{PendingTranslatePayload, TranslateManager};
use crate::{tray, windows};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShortcutConfig {
    pub clipboard: String,
    pub screenshot: String,
    pub translate: String,
    pub screenshot_translate: String,
}

impl Default for ShortcutConfig {
    fn default() -> Self {
        Self {
            clipboard: "Alt+V".to_string(),
            screenshot: "Alt+A".to_string(),
            translate: "Alt+T".to_string(),
            screenshot_translate: "Alt+S".to_string(),
        }
    }
}

#[derive(Debug, Clone)]
struct ParsedShortcuts {
    clipboard: Shortcut,
    screenshot: Shortcut,
    translate: Shortcut,
    screenshot_translate: Shortcut,
}

impl ParsedShortcuts {
    fn parse_and_validate(cfg: &ShortcutConfig) -> Result<Self, String> {
        let clipboard = parse_single("剪贴板历史", &cfg.clipboard)?;
        let translate = parse_single("划词 / 文本翻译", &cfg.translate)?;
        let screenshot_translate = parse_single("截图翻译", &cfg.screenshot_translate)?;
        let screenshot = parse_single("截图 & 贴图", &cfg.screenshot)?;

        let mut seen = HashSet::new();
        for (name, sc) in [
            ("剪贴板历史", clipboard),
            ("划词 / 文本翻译", translate),
            ("截图翻译", screenshot_translate),
            ("截图 & 贴图", screenshot),
        ] {
            if !seen.insert(sc.id()) {
                return Err(format!("快捷键冲突：「{name}」与其他功能的快捷键重复"));
            }
        }

        Ok(Self {
            clipboard,
            screenshot,
            translate,
            screenshot_translate,
        })
    }

    fn entries(&self) -> [(&'static str, Shortcut); 4] {
        [
            ("剪贴板历史", self.clipboard),
            ("划词 / 文本翻译", self.translate),
            ("截图翻译", self.screenshot_translate),
            ("截图 & 贴图", self.screenshot),
        ]
    }
}

fn parse_single(label: &str, raw: &str) -> Result<Shortcut, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(format!("「{label}」快捷键不能为空"));
    }
    let parsed = Shortcut::from_str(trimmed)
        .map_err(|e| format!("「{label}」快捷键格式无效 ({trimmed}): {e}"))?;
    if parsed.mods.is_empty() {
        return Err(format!(
            "「{label}」必须包含至少一个修饰键（如 Alt / Option / Cmd / Ctrl / Shift）"
        ));
    }
    Ok(parsed)
}

pub struct ShortcutManager {
    config_path: PathBuf,
    state: RwLock<(ShortcutConfig, ParsedShortcuts)>,
    paused: AtomicBool,
}

impl ShortcutManager {
    pub fn new(data_dir: &Path) -> Result<Arc<Self>, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let config_path = data_dir.join("shortcuts.json");

        let config = if config_path.exists() {
            fs::read_to_string(&config_path)
                .ok()
                .and_then(|s| serde_json::from_str::<ShortcutConfig>(&s).ok())
                .unwrap_or_default()
        } else {
            ShortcutConfig::default()
        };

        let (config, parsed) = match ParsedShortcuts::parse_and_validate(&config) {
            Ok(p) => (config, p),
            Err(_) => {
                let def = ShortcutConfig::default();
                let p = ParsedShortcuts::parse_and_validate(&def)?;
                (def, p)
            }
        };

        Ok(Arc::new(Self {
            config_path,
            state: RwLock::new((config, parsed)),
            paused: AtomicBool::new(false),
        }))
    }

    pub fn get_config(&self) -> ShortcutConfig {
        self.state
            .read()
            .map(|g| g.0.clone())
            .unwrap_or_default()
    }

    pub fn register_current(&self, app: &AppHandle) {
        let parsed = match self.state.read() {
            Ok(g) => g.1.clone(),
            Err(_) => return,
        };
        for (name, sc) in parsed.entries() {
            if let Err(err) = app.global_shortcut().register(sc) {
                eprintln!("[PinClip] Failed to register {name} shortcut ({sc}): {err}");
            }
        }
    }

    pub fn set_paused(&self, app: &AppHandle, paused: bool) -> Result<(), String> {
        if paused {
            app.global_shortcut()
                .unregister_all()
                .map_err(|e| format!("暂停全局快捷键失败: {e}"))?;
            self.paused.store(true, Ordering::SeqCst);
        } else {
            let _ = app.global_shortcut().unregister_all();
            self.register_current(app);
            self.paused.store(false, Ordering::SeqCst);
        }
        Ok(())
    }

    pub fn resume_if_paused(&self, app: &AppHandle) {
        if self.paused.swap(false, Ordering::SeqCst) {
            let _ = app.global_shortcut().unregister_all();
            self.register_current(app);
        }
    }

    pub fn update_config(
        &self,
        app: &AppHandle,
        next: ShortcutConfig,
    ) -> Result<ShortcutConfig, String> {
        let next_parsed = ParsedShortcuts::parse_and_validate(&next)?;
        let prev_parsed = self
            .state
            .read()
            .map(|g| g.1.clone())
            .map_err(|_| "Shortcut lock poisoned")?;

        let _ = app.global_shortcut().unregister_all();

        let mut failed: Option<String> = None;
        for (name, sc) in next_parsed.entries() {
            if let Err(err) = app.global_shortcut().register(sc) {
                failed = Some(format!(
                    "注册「{name}」快捷键失败（可能已被系统或其他软件占用）: {err}"
                ));
                break;
            }
        }

        if let Some(err_msg) = failed {
            // Roll back to previous working bindings.
            let _ = app.global_shortcut().unregister_all();
            for (_name, sc) in prev_parsed.entries() {
                let _ = app.global_shortcut().register(sc);
            }
            return Err(err_msg);
        }

        let json =
            serde_json::to_string_pretty(&next).map_err(|e| format!("序列化快捷键配置失败: {e}"))?;
        fs::write(&self.config_path, json).map_err(|e| format!("保存快捷键配置失败: {e}"))?;

        if let Ok(mut guard) = self.state.write() {
            *guard = (next.clone(), next_parsed);
        }

        let locale = app
            .try_state::<Arc<AppSettingsManager>>()
            .map(|m| m.resolved_locale())
            .unwrap_or("zh-CN");
        let _ = tray::refresh_tray_menu(app, &next, locale);
        let _ = app.emit("shortcuts:changed", &next);
        Ok(next)
    }

    pub fn handle_shortcut(&self, app: &AppHandle, shortcut: &Shortcut) {
        let parsed = match self.state.read() {
            Ok(g) => g.1.clone(),
            Err(_) => return,
        };

        if shortcut.id() == parsed.clipboard.id() {
            if let Err(err) = windows::toggle_window(app, "clipboard") {
                eprintln!("[PinClip] Clipboard shortcut failed: {err}");
            }
        } else if shortcut.id() == parsed.screenshot.id() {
            trigger_screenshot_annotate(app);
        } else if shortcut.id() == parsed.translate.id() {
            trigger_selection_translate(app);
        } else if shortcut.id() == parsed.screenshot_translate.id() {
            trigger_screenshot_translate(app);
        }
    }
}

pub fn trigger_selection_translate(app: &AppHandle) {
    let app_handle = app.clone();
    thread::spawn(move || {
        let selected = app_handle
            .try_state::<Arc<ClipboardManager>>()
            .and_then(|cb| paste::capture_selected_text(&cb));

        if let Some(text) = selected {
            if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                tm.set_pending(PendingTranslatePayload::Text { text });
            }
            let _ = windows::show_window(&app_handle, "translate");
            let _ = app_handle.emit("translate:pending", ());
        } else {
            let _ = windows::show_window(&app_handle, "translate");
        }
    });
}

pub fn trigger_screenshot_translate(app: &AppHandle) {
    let app_handle = app.clone();
    thread::spawn(move || {
        if let Some(win) = app_handle.get_webview_window("translate") {
            if win.is_visible().unwrap_or(false) {
                let _ = win.hide();
                thread::sleep(std::time::Duration::from_millis(50));
            }
        }

        #[cfg(target_os = "macos")]
        {
            match screenshot::capture_region_native_macos() {
                Ok(screenshot::NativeCaptureOutcome::Captured(rgba, png_bytes)) => {
                    if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                        if let Err(err) = screenshot::dispatch_image_translate(
                            &app_handle,
                            &tm,
                            rgba,
                            png_bytes,
                            None,
                            None,
                        ) {
                            tm.set_pending(PendingTranslatePayload::Error { message: err });
                            let _ = windows::show_window(&app_handle, "translate");
                            let _ = app_handle.emit("translate:pending", ());
                        }
                    }
                }
                Ok(screenshot::NativeCaptureOutcome::Cancelled) => {}
                Err(err) => {
                    if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                        tm.set_pending(PendingTranslatePayload::Error { message: err });
                    }
                    let _ = windows::show_window(&app_handle, "translate");
                    let _ = app_handle.emit("translate:pending", ());
                }
            }
        }

        #[cfg(not(target_os = "macos"))]
        {
            let Some(sm) = app_handle.try_state::<Arc<ScreenshotManager>>() else {
                return;
            };
            if let Err(err) = sm.start_capture(&app_handle, "translate") {
                if let Some(tm) = app_handle.try_state::<Arc<TranslateManager>>() {
                    tm.set_pending(PendingTranslatePayload::Error { message: err });
                }
                let _ = windows::show_window(&app_handle, "translate");
                let _ = app_handle.emit("translate:pending", ());
            }
        }
    });
}

pub fn trigger_screenshot_annotate(app: &AppHandle) {
    let app_handle = app.clone();
    thread::spawn(move || {
        if let Some(win) = app_handle.get_webview_window("editor") {
            if win.is_visible().unwrap_or(false) {
                let _ = win.hide();
                thread::sleep(std::time::Duration::from_millis(50));
            }
        }

        #[cfg(target_os = "macos")]
        {
            match screenshot::capture_region_native_macos() {
                Ok(screenshot::NativeCaptureOutcome::Captured(rgba, png_bytes)) => {
                    if let Some(pm) = app_handle.try_state::<Arc<PinManager>>() {
                        if let Err(err) = pm.open_editor_with_png(
                            &app_handle,
                            &png_bytes,
                            rgba.width(),
                            rgba.height(),
                        ) {
                            eprintln!("[PinClip] Failed to open screenshot editor: {err}");
                        }
                    }
                }
                Ok(screenshot::NativeCaptureOutcome::Cancelled) => {}
                Err(err) => {
                    eprintln!("[PinClip] Native screenshot failed: {err}");
                }
            }
        }

        #[cfg(not(target_os = "macos"))]
        {
            if let Some(sm) = app_handle.try_state::<Arc<ScreenshotManager>>() {
                if let Err(err) = sm.start_capture(&app_handle, "annotate") {
                    eprintln!("[PinClip] Screenshot capture failed: {err}");
                }
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_shortcuts_and_rejects_duplicates_or_unmodified() {
        assert!(ParsedShortcuts::parse_and_validate(&ShortcutConfig::default()).is_ok());

        let dup = ShortcutConfig {
            clipboard: "Alt+V".to_string(),
            translate: "Alt+V".to_string(),
            screenshot_translate: "Alt+S".to_string(),
            screenshot: "Alt+A".to_string(),
        };
        assert!(ParsedShortcuts::parse_and_validate(&dup).is_err());

        let no_mod = ShortcutConfig {
            clipboard: "V".to_string(),
            ..Default::default()
        };
        assert!(ParsedShortcuts::parse_and_validate(&no_mod).is_err());
    }
}
