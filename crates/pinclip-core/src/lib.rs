pub mod backup;
pub mod clipboard;
pub mod imaging;
pub mod settings;
pub mod shortcuts;
pub mod translate;

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::Serialize;

use backup::BackupManager;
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

/// Result of a manual WebDAV backup upload.
#[derive(Debug, Clone, Serialize)]
pub struct BackupRunResult {
    pub bytes: u64,
    pub encrypted: bool,
    pub include_images: bool,
    pub image_count: usize,
}

/// Summary of what a restore replaced.
#[derive(Debug, Clone, Default, Serialize)]
pub struct BackupRestoreResult {
    pub restored_settings: bool,
    pub restored_shortcuts: bool,
    pub restored_plugins: bool,
    pub restored_clipboard: bool,
    pub restored_images: usize,
    pub safety_path: Option<String>,
}

/// Top-level facade owning all shared PinClip services and a lazily-initialized Tokio runtime.
pub struct PinClipCore {
    pub data_dir: PathBuf,
    pub settings: Arc<AppSettingsManager>,
    pub shortcuts: Arc<ShortcutStore>,
    pub clipboard: Arc<ClipboardManager>,
    pub translate: Arc<TranslateManager>,
    pub backup: Arc<BackupManager>,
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
        let backup = BackupManager::new(data_dir)?;

        Ok(Self {
            data_dir: data_dir.to_path_buf(),
            settings,
            shortcuts,
            clipboard,
            translate,
            backup,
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

    /// Manual backup (WebDAV or iCloud Drive, per `backup_config.json`): snapshot
    /// clipboard db, zip settings/plugins/clipboard data, optionally encrypt with
    /// the passphrase, then store the package with the configured provider.
    pub fn run_backup(&self, passphrase: Option<&str>) -> Result<BackupRunResult, String> {
        let cfg = self.backup.get_config();
        cfg.validate()?;
        // Fail fast when iCloud Drive is disabled, before taking a DB snapshot.
        let icloud_root = if cfg.is_icloud() {
            Some(backup::available_icloud_root()?)
        } else {
            None
        };
        let snapshot_path = self
            .data_dir
            .join(format!("clipboard_backup_snapshot_{}.db", unique_stamp()));
        let result = (|| -> Result<BackupRunResult, String> {
            self.clipboard.snapshot_database_to(&snapshot_path)?;
            let (zip_bytes, image_count) = backup::build_archive(
                &self.data_dir,
                &snapshot_path,
                cfg.include_images,
                env!("CARGO_PKG_VERSION"),
            )?;
            let encrypted = passphrase.map(str::trim).is_some_and(|s| !s.is_empty());
            let payload = backup::pack_backup(&zip_bytes, passphrase)?;
            match &icloud_root {
                Some(root) => backup::icloud_upload(
                    root,
                    &cfg.remote_dir,
                    backup::REMOTE_FILE_NAME,
                    &payload,
                )?,
                None => self
                    .runtime()?
                    .block_on(backup::webdav_upload(&cfg, backup::REMOTE_FILE_NAME, &payload))?,
            }
            Ok(BackupRunResult {
                bytes: payload.len() as u64,
                encrypted,
                include_images: cfg.include_images,
                image_count,
            })
        })();
        let _ = fs::remove_file(&snapshot_path);
        result
    }

    /// Loads the latest backup from the configured provider and restores settings,
    /// shortcuts, translator plugins and clipboard history (replacing current data
    /// after a safety snapshot).
    pub fn restore_backup(
        &self,
        passphrase: Option<&str>,
    ) -> Result<BackupRestoreResult, String> {
        let cfg = self.backup.get_config();
        cfg.validate()?;
        let payload = if cfg.is_icloud() {
            let root = backup::available_icloud_root()?;
            backup::icloud_download(&root, &cfg.remote_dir, backup::REMOTE_FILE_NAME)?
        } else {
            self.runtime()?
                .block_on(backup::webdav_download(&cfg, backup::REMOTE_FILE_NAME))?
        };
        let zip_bytes = backup::unpack_backup(&payload, passphrase)?;

        let stamp = unique_stamp();
        let workspace = self.data_dir.join(format!(".restore_workspace_{stamp}"));
        fs::create_dir_all(&workspace)
            .map_err(|e| format!("Failed to create restore workspace: {e}"))?;
        let result = self.apply_restored_backup(&zip_bytes, &workspace);
        let _ = fs::remove_dir_all(&workspace);
        result
    }

    fn apply_restored_backup(
        &self,
        zip_bytes: &[u8],
        workspace: &Path,
    ) -> Result<BackupRestoreResult, String> {
        let extracted = backup::extract_archive(zip_bytes, workspace)?;
        if !extracted.has_anything() {
            return Err("Backup file does not contain any restorable data".to_string());
        }

        // Validate every entry before touching live data.
        let settings_src = workspace.join("app_settings.json");
        if extracted.has_app_settings {
            let raw = fs::read_to_string(&settings_src).map_err(|e| e.to_string())?;
            serde_json::from_str::<settings::AppSettings>(&raw)
                .map_err(|e| format!("Backup contains invalid app settings: {e}"))?;
        }
        let shortcuts_src = workspace.join("shortcuts.json");
        if extracted.has_shortcuts {
            let raw = fs::read_to_string(&shortcuts_src).map_err(|e| e.to_string())?;
            let parsed: shortcuts::ShortcutConfig = serde_json::from_str(&raw)
                .map_err(|e| format!("Backup contains invalid shortcuts: {e}"))?;
            shortcuts::validate_shortcut_config(&parsed)?;
        }
        if extracted.has_plugin_state {
            let raw = fs::read_to_string(workspace.join("plugin_state.json"))
                .map_err(|e| e.to_string())?;
            serde_json::from_str::<serde_json::Value>(&raw)
                .map_err(|e| format!("Backup contains invalid plugin state: {e}"))?;
        }
        let restored_plugins_dir = workspace.join("plugins");
        if extracted.has_plugin_files {
            let entries = fs::read_dir(&restored_plugins_dir).map_err(|e| e.to_string())?;
            for entry in entries.flatten() {
                let path = entry.path();
                if !path.is_file() {
                    continue;
                }
                let raw = fs::read_to_string(&path).map_err(|e| e.to_string())?;
                serde_json::from_str::<serde_json::Value>(&raw).map_err(|e| {
                    format!(
                        "Backup contains invalid plugin file {}: {e}",
                        entry.file_name().to_string_lossy()
                    )
                })?;
            }
        }
        let restored_db = workspace.join("clipboard.db");
        if extracted.has_clipboard_db {
            let conn = rusqlite::Connection::open_with_flags(
                &restored_db,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            )
            .map_err(|e| format!("Backup clipboard database cannot be opened: {e}"))?;
            let has_items: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'clipboard_items'",
                    [],
                    |r| r.get(0),
                )
                .map_err(|e| e.to_string())?;
            if has_items == 0 {
                return Err("Backup clipboard database is missing its items table".to_string());
            }
        }

        // Best-effort local safety copy of the current data so a restore can be undone.
        let safety_path = self
            .save_restore_safety()
            .ok()
            .map(|p| p.to_string_lossy().to_string());
        let mut result = BackupRestoreResult {
            safety_path,
            ..Default::default()
        };

        if extracted.has_app_settings {
            fs::copy(&settings_src, self.data_dir.join("app_settings.json"))
                .map_err(|e| format!("Failed to restore settings: {e}"))?;
            self.settings.reload_from_disk()?;
            result.restored_settings = true;
        }
        if extracted.has_shortcuts {
            fs::copy(&shortcuts_src, self.data_dir.join("shortcuts.json"))
                .map_err(|e| format!("Failed to restore shortcuts: {e}"))?;
            self.shortcuts.reload_from_disk()?;
            result.restored_shortcuts = true;
        }
        if extracted.has_plugins() {
            let plugins_dir = self.data_dir.join("plugins");
            fs::create_dir_all(&plugins_dir)
                .map_err(|e| format!("Failed to create plugins dir: {e}"))?;
            // Replace custom plugin definitions with the backup's set.
            if let Ok(entries) = fs::read_dir(&plugins_dir) {
                for entry in entries.flatten() {
                    let path = entry.path();
                    if path.is_file() {
                        let _ = fs::remove_file(path);
                    }
                }
            }
            if extracted.has_plugin_files {
                if let Ok(entries) = fs::read_dir(&restored_plugins_dir) {
                    for entry in entries.flatten() {
                        let path = entry.path();
                        if path.is_file() {
                            fs::copy(&path, plugins_dir.join(entry.file_name()))
                                .map_err(|e| format!("Failed to restore plugin file: {e}"))?;
                        }
                    }
                }
            }
            if extracted.has_plugin_state {
                fs::copy(
                    workspace.join("plugin_state.json"),
                    self.data_dir.join("plugin_state.json"),
                )
                .map_err(|e| format!("Failed to restore plugin state: {e}"))?;
            }
            self.translate.reload_from_disk()?;
            result.restored_plugins = true;
        }
        if extracted.has_clipboard_db {
            let restored_images_dir = workspace.join("clipboard_images");
            let images_source = if extracted.image_files > 0 {
                Some(restored_images_dir.as_path())
            } else {
                None
            };
            let restored_images = self
                .clipboard
                .restore_database_from(&restored_db, images_source)?;
            result.restored_clipboard = true;
            result.restored_images = restored_images;
        }
        Ok(result)
    }

    /// Copies the current settings/plugins and a clipboard db snapshot into `restore_safety/`.
    fn save_restore_safety(&self) -> Result<PathBuf, String> {
        let dir = self.data_dir.join("restore_safety");
        fs::create_dir_all(&dir).map_err(|e| format!("Failed to create safety folder: {e}"))?;
        for name in ["app_settings.json", "shortcuts.json", "plugin_state.json"] {
            let src = self.data_dir.join(name);
            if src.exists() {
                let _ = fs::copy(&src, dir.join(name));
            }
        }
        let safety_plugins = dir.join("plugins");
        let _ = fs::create_dir_all(&safety_plugins);
        if let Ok(entries) = fs::read_dir(&safety_plugins) {
            for entry in entries.flatten() {
                if entry.path().is_file() {
                    let _ = fs::remove_file(entry.path());
                }
            }
        }
        if let Ok(entries) = fs::read_dir(self.data_dir.join("plugins")) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_file() {
                    let _ = fs::copy(&path, safety_plugins.join(entry.file_name()));
                }
            }
        }
        let _ = self.clipboard.snapshot_database_to(&dir.join("clipboard.db"));
        Ok(dir)
    }

    pub fn system_permissions(&self, prompt_accessibility: bool, prompt_screen: bool) -> SystemPermissionsStatus {
        SystemPermissionsStatus {
            platform: std::env::consts::OS.to_string(),
            accessibility: clipboard::paste::check_accessibility(prompt_accessibility),
            screen_recording: imaging::check_screen_recording(prompt_screen),
        }
    }
}

fn unique_stamp() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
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
