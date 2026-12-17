pub mod clipboard;
pub mod imaging;
pub mod settings;
pub mod shortcuts;
pub mod translate;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use serde::Serialize;

use clipboard::listener::{self, ListenerHandle};
use clipboard::ClipboardManager;
use settings::AppSettingsManager;
use shortcuts::ShortcutStore;
use translate::TranslateManager;

#[derive(Debug, Clone, Serialize)]
pub struct SystemPermissionsStatus {
    pub platform: String,
    pub accessibility: bool,
    pub screen_recording: bool,
}

/// Top-level facade owning all shared PinClip services and a lazily-initialized Tokio runtime.
pub struct PinClipCore {
    pub data_dir: PathBuf,
    pub settings: Arc<AppSettingsManager>,
    pub shortcuts: Arc<ShortcutStore>,
    pub clipboard: Arc<ClipboardManager>,
    pub translate: Arc<TranslateManager>,
    runtime: OnceLock<Result<tokio::runtime::Runtime, String>>,
    listener_handle: Mutex<Option<ListenerHandle>>,
}

impl PinClipCore {
    pub fn new(data_dir: &Path) -> Result<Self, String> {
        let settings = AppSettingsManager::new(data_dir)?;
        let shortcuts = ShortcutStore::new(data_dir)?;
        let initial_clip_settings = settings.get_clipboard_settings();
        let clipboard = ClipboardManager::new(data_dir, &initial_clip_settings)?;
        let translate = TranslateManager::new(data_dir)?;

        Ok(Self {
            data_dir: data_dir.to_path_buf(),
            settings,
            shortcuts,
            clipboard,
            translate,
            runtime: OnceLock::new(),
            listener_handle: Mutex::new(None),
        })
    }

    /// Lazily initializes the multi-threaded Tokio runtime on first async call (e.g. translation),
    /// avoiding idle worker threads and memory pages during pure clipboard/screenshot background usage.
    pub fn runtime(&self) -> Result<&tokio::runtime::Runtime, String> {
        self.runtime
            .get_or_init(|| {
                tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()
                    .map_err(|e| format!("Failed to initialize Tokio runtime: {e}"))
            })
            .as_ref()
            .map_err(Clone::clone)
    }

    /// Reclaims transient caches (e.g. SQLite page cache) when the app transitions to idle.
    pub fn trim_memory(&self) {
        self.clipboard.shrink_memory();
    }

    pub fn start_clipboard_watcher(&self) {
        if let Ok(mut guard) = self.listener_handle.lock() {
            if guard.is_none() {
                *guard = Some(listener::spawn_listener(self.clipboard.clone()));
            }
        }
    }

    pub fn stop_clipboard_watcher(&self) {
        if let Ok(mut guard) = self.listener_handle.lock() {
            if let Some(handle) = guard.take() {
                handle.stop();
            }
        }
    }

    pub fn system_permissions(&self, prompt_accessibility: bool, prompt_screen: bool) -> SystemPermissionsStatus {
        SystemPermissionsStatus {
            platform: std::env::consts::OS.to_string(),
            accessibility: clipboard::paste::check_accessibility(prompt_accessibility),
            screen_recording: imaging::check_screen_recording(prompt_screen),
        }
    }
}

/// Resolves the standard PinClip data directory compatible with the existing Tauri app (`com.pinclip.app`)
/// so existing clipboard history, plugins, and settings seamlessly carry over!
pub fn default_data_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Ok(appdata) = std::env::var("APPDATA") {
            return PathBuf::from(appdata).join("com.pinclip.app");
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("com.pinclip.app");
        }
    }
    std::env::temp_dir().join("com.pinclip.app")
}
