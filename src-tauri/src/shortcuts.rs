use serde::{Deserialize, Serialize};
use tauri::AppHandle;
use tauri_plugin_global_shortcut::{Code, GlobalShortcutExt, Modifiers, Shortcut};

use crate::windows;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShortcutConfig {
    pub clipboard: String,
    pub screenshot: String,
    pub translate: String,
}

impl Default for ShortcutConfig {
    fn default() -> Self {
        Self {
            clipboard: "Alt+V".to_string(),
            screenshot: "Alt+A".to_string(),
            translate: "Alt+T".to_string(),
        }
    }
}

pub fn clipboard_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyV)
}

pub fn screenshot_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyA)
}

pub fn translate_shortcut() -> Shortcut {
    Shortcut::new(Some(Modifiers::ALT), Code::KeyT)
}

pub fn register_default_shortcuts(app: &AppHandle) {
    let shortcuts = [
        ("clipboard", clipboard_shortcut()),
        ("screenshot", screenshot_shortcut()),
        ("translate", translate_shortcut()),
    ];

    for (name, shortcut) in shortcuts {
        if let Err(err) = app.global_shortcut().register(shortcut) {
            eprintln!("[PinClip] Failed to register {name} shortcut ({shortcut}): {err}");
        }
    }
}

pub fn handle_shortcut(app: &AppHandle, shortcut: &Shortcut) {
    let result = if *shortcut == clipboard_shortcut() {
        windows::toggle_window(app, "clipboard")
    } else if *shortcut == screenshot_shortcut() {
        windows::toggle_window(app, "screenshot")
    } else if *shortcut == translate_shortcut() {
        windows::toggle_window(app, "translate")
    } else {
        Ok(())
    };

    if let Err(err) = result {
        eprintln!("[PinClip] Shortcut action failed: {err}");
    }
}
