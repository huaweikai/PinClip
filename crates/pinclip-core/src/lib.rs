pub mod backup;
pub mod clipboard;
pub mod dev_tools;
pub mod diff;
pub mod imaging;
pub mod ocr_onnx;
pub mod ocr_pack;
pub mod ort_runtime;
pub mod pack_worker;
pub mod packs;
pub mod privacy;
pub mod privacy_scan;
pub mod privacy_avatar;
pub mod privacy_face_onnx;
pub mod privacy_ner;
pub mod privacy_pack;
pub mod qr_gen;
pub mod recorder;
pub mod scroll_stitch;
mod secret_store;
pub mod settings;
pub mod shortcuts;
pub mod table_ocr;
pub mod translate;

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::Serialize;

use backup::BackupManager;
use clipboard::listener::{self, ListenerHandle};
use clipboard::ClipboardManager;
use scroll_stitch::ScrollSessionManager;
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

/// UI view of backup status; adds whether a passphrase is saved in OS secure storage.
#[derive(Debug, Clone, Serialize)]
pub struct BackupStateView {
    pub last_success_at_ms: Option<i64>,
    pub last_attempt_at_ms: Option<i64>,
    pub last_fingerprint: Option<String>,
    pub last_error: Option<String>,
    pub last_error_at_ms: Option<i64>,
    pub has_saved_passphrase: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct BackupVersion {
    pub name: String,
    pub created_at_ms: Option<i64>,
    pub size: Option<u64>,
    pub latest: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct AutoBackupOutcome {
    pub ran: bool,
    pub status: String,
    pub reason: Option<String>,
    pub result: Option<BackupRunResult>,
    pub error: Option<String>,
}

impl AutoBackupOutcome {
    fn skipped(reason: &str) -> Self {
        Self::skipped_with(reason, None)
    }

    fn skipped_with(reason: &str, error: Option<String>) -> Self {
        Self {
            ran: false,
            status: "skipped".to_string(),
            reason: Some(reason.to_string()),
            result: None,
            error,
        }
    }

    fn failed(error: String) -> Self {
        Self {
            ran: true,
            status: "failed".to_string(),
            reason: None,
            result: None,
            error: Some(error),
        }
    }
}

/// Top-level facade owning all shared PinClip services and a lazily-initialized Tokio runtime.
pub struct PinClipCore {
    pub data_dir: PathBuf,
    pub settings: Arc<AppSettingsManager>,
    pub shortcuts: Arc<ShortcutStore>,
    pub clipboard: Arc<ClipboardManager>,
    pub translate: Arc<TranslateManager>,
    pub backup: Arc<BackupManager>,
    pub scroll: ScrollSessionManager,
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
            scroll: ScrollSessionManager::new(),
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

    /// Reclaims transient caches (e.g. SQLite page cache & freed OS heap pages) when idle.
    pub fn trim_memory(&self) {
        self.clipboard.shrink_memory();
        crate::ort_runtime::reclaim_os_memory();
    }

    pub fn start_clipboard_watcher(&self) {
        if let Ok(mut guard) = self.listener_handle.lock() {
            if guard.is_none() {
                *guard = Some(listener::spawn_listener(self.clipboard.clone()));
            }
        }
        self.clipboard.ensure_ocr_indexer();
    }

    pub fn stop_clipboard_watcher(&self) {
        self.clipboard.stop_ocr_indexer();
        if let Ok(mut guard) = self.listener_handle.lock() {
            if let Some(handle) = guard.take() {
                handle.stop();
            }
        }
    }

    /// Shuts down background workers (including the isolated `PinClip-PackWorker` child process).
    pub fn shutdown(&self) {
        self.stop_clipboard_watcher();
        crate::pack_worker::shutdown_worker();
    }

    /// Manual backup (WebDAV or iCloud Drive, per `backup_config.json`): snapshot
    /// clipboard db, zip settings/plugins/clipboard data, optionally encrypt with
    /// the passphrase (entered or saved in OS secure storage), then write a
    /// timestamped version when enabled plus the fixed latest file.
    pub fn run_backup(&self, passphrase: Option<&str>) -> Result<BackupRunResult, String> {
        let cfg = self.backup.get_config();
        cfg.validate()?;
        let icloud_root = if cfg.is_icloud() {
            Some(backup::available_icloud_root()?)
        } else {
            None
        };
        let resolved = self.resolve_backup_passphrase(passphrase)?;
        let _guard = self.backup.lock_run();
        self.run_backup_locked(&cfg, icloud_root.as_deref(), resolved.as_deref())
    }

    fn run_backup_locked(
        &self,
        cfg: &backup::BackupConfig,
        icloud_root: Option<&Path>,
        passphrase: Option<&str>,
    ) -> Result<BackupRunResult, String> {
        let started_at = now_millis();
        let snapshot_path = self
            .data_dir
            .join(format!("clipboard_backup_snapshot_{}.db", unique_stamp()));
        let mut fingerprint: Option<String> = None;
        let result = (|| -> Result<BackupRunResult, String> {
            fingerprint = backup::data_fingerprint(&self.data_dir, cfg.include_images).ok();
            self.clipboard.snapshot_database_to(&snapshot_path)?;
            let (zip_bytes, image_count) = backup::build_archive(
                &self.data_dir,
                &snapshot_path,
                cfg.include_images,
                env!("CARGO_PKG_VERSION"),
            )?;
            let encrypted = passphrase.map(str::trim).is_some_and(|s| !s.is_empty());
            let payload = backup::pack_backup(&zip_bytes, passphrase)?;
            if cfg.version_count > 0 {
                let version_name = backup::version_file_name(started_at / 1000);
                self.upload_backup_file(cfg, icloud_root, &version_name, &payload)?;
            }
            self.upload_backup_file(cfg, icloud_root, backup::REMOTE_FILE_NAME, &payload)?;
            // Retention: prune old timestamped versions (best-effort; never fails the backup).
            if let Ok(entries) = self.list_backup_entries(cfg, icloud_root) {
                for old in backup::versions_to_prune(&entries, cfg.version_count) {
                    let _ = self.delete_backup_file(cfg, icloud_root, &old);
                }
            }
            Ok(BackupRunResult {
                bytes: payload.len() as u64,
                encrypted,
                include_images: cfg.include_images,
                image_count,
            })
        })();
        let _ = fs::remove_file(&snapshot_path);
        match &result {
            Ok(_) => self.backup.update_state(|s| {
                s.last_success_at_ms = Some(started_at);
                s.last_attempt_at_ms = Some(started_at);
                s.last_fingerprint = fingerprint.clone();
                s.last_error = None;
                s.last_error_at_ms = None;
            }),
            Err(err) => {
                let message = err.clone();
                self.backup.update_state(|s| {
                    s.last_attempt_at_ms = Some(started_at);
                    s.last_error = Some(message);
                    s.last_error_at_ms = Some(started_at);
                })
            }
        }
        result
    }

    fn resolve_backup_passphrase(&self, entered: Option<&str>) -> Result<Option<String>, String> {
        if let Some(pass) = entered.map(str::trim).filter(|s| !s.is_empty()) {
            return Ok(Some(pass.to_string()));
        }
        let cfg = self.backup.get_config();
        if cfg.save_passphrase {
            return match crate::secret_store::load_passphrase(&self.data_dir)? {
                Some(saved) if !saved.trim().is_empty() => Ok(Some(saved)),
                _ => Err(
                    "Saved backup passphrase is not available; re-enter it in Settings".to_string(),
                ),
            };
        }
        Ok(None)
    }

    /// Validates + persists backup settings, storing/removing the OS-protected
    /// passphrase when `save_passphrase` changes. An empty `passphrase` with
    /// `save_passphrase == true` keeps the previously saved secret.
    pub fn save_backup_config(
        &self,
        cfg: backup::BackupConfig,
        passphrase: Option<&str>,
    ) -> Result<backup::BackupConfig, String> {
        let entered = passphrase.map(str::trim).filter(|s| !s.is_empty());
        if cfg.save_passphrase {
            if let Some(pass) = entered {
                crate::secret_store::store_passphrase(&self.data_dir, pass)?;
            }
        } else {
            let _ = crate::secret_store::delete_passphrase(&self.data_dir);
        }
        self.backup.save_config(cfg)
    }

    fn upload_backup_file(
        &self,
        cfg: &backup::BackupConfig,
        icloud_root: Option<&Path>,
        file_name: &str,
        payload: &[u8],
    ) -> Result<(), String> {
        match icloud_root {
            Some(root) => backup::icloud_upload(root, &cfg.remote_dir, file_name, payload),
            None => self
                .runtime()?
                .block_on(backup::webdav_upload(cfg, file_name, payload)),
        }
    }

    fn list_backup_entries(
        &self,
        cfg: &backup::BackupConfig,
        icloud_root: Option<&Path>,
    ) -> Result<Vec<backup::RemoteEntry>, String> {
        match icloud_root {
            Some(root) => backup::icloud_list(root, &cfg.remote_dir),
            None => self.runtime()?.block_on(backup::webdav_list(cfg)),
        }
    }

    fn delete_backup_file(
        &self,
        cfg: &backup::BackupConfig,
        icloud_root: Option<&Path>,
        file_name: &str,
    ) -> Result<(), String> {
        match icloud_root {
            Some(root) => backup::icloud_delete(root, &cfg.remote_dir, file_name),
            None => self.runtime()?.block_on(backup::webdav_delete(cfg, file_name)),
        }
    }

    /// Auto-backup decision + execution: runs only when enabled, due, the data
    /// fingerprint changed since the last successful backup, and not cooling down
    /// after a failed attempt.
    pub fn auto_backup_tick(&self) -> AutoBackupOutcome {
        let cfg = self.backup.get_config();
        if !cfg.auto_enabled {
            return AutoBackupOutcome::skipped("disabled");
        }
        if let Err(err) = cfg.validate() {
            return AutoBackupOutcome::skipped_with("config_invalid", Some(err));
        }
        let icloud_root = if cfg.is_icloud() {
            match backup::available_icloud_root() {
                Ok(root) => Some(root),
                Err(_) => return AutoBackupOutcome::skipped("provider_unavailable"),
            }
        } else {
            None
        };
        let fingerprint = match backup::data_fingerprint(&self.data_dir, cfg.include_images) {
            Ok(fp) => fp,
            Err(err) => return AutoBackupOutcome::skipped_with("fingerprint_failed", Some(err)),
        };
        let state = self.backup.state();
        match backup::auto_decision(&cfg, &state, now_millis(), &fingerprint) {
            backup::AutoDecision::Due => {}
            backup::AutoDecision::Skip(reason) => return AutoBackupOutcome::skipped(reason),
        }
        let resolved = match self.resolve_backup_passphrase(None) {
            Ok(pass) => pass,
            Err(err) => {
                let err_at = now_millis();
                let message = err.clone();
                self.backup.update_state(|s| {
                    s.last_attempt_at_ms = Some(err_at);
                    s.last_error = Some(message);
                    s.last_error_at_ms = Some(err_at);
                });
                return AutoBackupOutcome::failed(err);
            }
        };
        let _guard = match self.backup.try_lock_run() {
            Some(guard) => guard,
            None => return AutoBackupOutcome::skipped("busy"),
        };
        match self.run_backup_locked(&cfg, icloud_root.as_deref(), resolved.as_deref()) {
            Ok(result) => AutoBackupOutcome {
                ran: true,
                status: "done".to_string(),
                reason: None,
                result: Some(result),
                error: None,
            },
            Err(err) => AutoBackupOutcome::failed(err),
        }
    }

    /// Lists the fixed latest file plus timestamped history versions, newest first.
    pub fn list_backup_versions(&self) -> Result<Vec<BackupVersion>, String> {
        let cfg = self.backup.get_config();
        cfg.validate()?;
        let icloud_root = if cfg.is_icloud() {
            Some(backup::available_icloud_root()?)
        } else {
            None
        };
        let entries = self.list_backup_entries(&cfg, icloud_root.as_deref())?;
        let state = self.backup.state();
        let mut versions: Vec<BackupVersion> = entries
            .into_iter()
            .map(|entry| {
                let latest = entry.name == backup::REMOTE_FILE_NAME;
                let created_at_ms = if latest {
                    state.last_success_at_ms
                } else {
                    backup::parse_version_timestamp(&entry.name).map(|secs| secs * 1000)
                };
                BackupVersion {
                    name: entry.name,
                    created_at_ms,
                    size: entry.size,
                    latest,
                }
            })
            .collect();
        versions.sort_by(|a, b| {
            b.latest.cmp(&a.latest).then(
                b.created_at_ms
                    .unwrap_or(0)
                    .cmp(&a.created_at_ms.unwrap_or(0)),
            )
        });
        Ok(versions)
    }

    pub fn backup_state_view(&self) -> BackupStateView {
        let state = self.backup.state();
        let has_saved_passphrase = crate::secret_store::load_passphrase(&self.data_dir)
            .ok()
            .flatten()
            .is_some_and(|s| !s.trim().is_empty());
        BackupStateView {
            last_success_at_ms: state.last_success_at_ms,
            last_attempt_at_ms: state.last_attempt_at_ms,
            last_fingerprint: state.last_fingerprint,
            last_error: state.last_error,
            last_error_at_ms: state.last_error_at_ms,
            has_saved_passphrase,
        }
    }

    /// Loads the latest (or a specific versioned) backup from the configured
    /// provider and restores settings, shortcuts, translator plugins and clipboard
    /// history (replacing current data after a safety snapshot).
    pub fn restore_backup(
        &self,
        passphrase: Option<&str>,
        version: Option<&str>,
    ) -> Result<BackupRestoreResult, String> {
        let _run = self.backup.lock_run();
        let cfg = self.backup.get_config();
        cfg.validate()?;
        let file_name = version
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(backup::REMOTE_FILE_NAME);
        if !backup::is_valid_backup_name(file_name) {
            return Err("Invalid backup version name".to_string());
        }
        let resolved = self.resolve_backup_passphrase(passphrase)?;
        let payload = if cfg.is_icloud() {
            let root = backup::available_icloud_root()?;
            backup::icloud_download(&root, &cfg.remote_dir, file_name)?
        } else {
            self.runtime()?
                .block_on(backup::webdav_download(&cfg, file_name))?
        };
        let zip_bytes = backup::unpack_backup(&payload, resolved.as_deref())?;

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
        let settings = if extracted.has_app_settings {
            let raw = fs::read_to_string(&settings_src).map_err(|e| e.to_string())?;
            let mut settings = serde_json::from_str::<settings::AppSettings>(&raw)
                .map_err(|e| format!("Backup contains invalid app settings: {e}"))?;
            settings::normalize_loaded(&mut settings);
            Some(settings)
        } else {
            None
        };
        let shortcuts_src = workspace.join("shortcuts.json");
        let shortcuts = if extracted.has_shortcuts {
            let raw = fs::read_to_string(&shortcuts_src).map_err(|e| e.to_string())?;
            let parsed: shortcuts::ShortcutConfig = serde_json::from_str(&raw)
                .map_err(|e| format!("Backup contains invalid shortcuts: {e}"))?;
            Some(
                shortcuts::migrate_and_validate_loaded(parsed)
                    .ok_or_else(|| "Backup contains invalid shortcuts".to_string())?,
            )
        } else {
            None
        };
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

        let mut old_paths = Vec::new();
        let mut new_paths = Vec::new();
        for (name, present) in [
            ("app_settings.json", extracted.has_app_settings),
            ("shortcuts.json", extracted.has_shortcuts),
            ("plugin_state.json", extracted.has_plugin_state),
        ] {
            if present {
                let path = PathBuf::from(name);
                if self.data_dir.join(&path).try_exists().map_err(|e| e.to_string())? {
                    old_paths.push(path.clone());
                }
                new_paths.push(path);
            }
        }
        if extracted.has_plugins() {
            let plugins_dir = self.data_dir.join("plugins");
            fs::create_dir_all(&plugins_dir).map_err(|e| e.to_string())?;
            for name in filenames_in(&plugins_dir).map_err(|e| e.to_string())? {
                old_paths.push(Path::new("plugins").join(name));
            }
            if extracted.has_plugin_files {
                for name in filenames_in(&restored_plugins_dir).map_err(|e| e.to_string())? {
                    new_paths.push(Path::new("plugins").join(name));
                }
            }
        }

        let safety = self.save_restore_safety(workspace)?;
        let displaced = workspace.join("original");
        fs::create_dir_all(displaced.join("plugins")).map_err(|e| e.to_string())?;
        let mut moved = Vec::new();
        let mut installed = Vec::new();
        let result = (|| {
            // Move every old name first so case-only renames work on case-insensitive volumes.
            for path in old_paths {
                let live = self.data_dir.join(&path);
                if !live.is_file() {
                    return Err(format!("Restore target is not a file: {}", live.display()));
                }
                fs::rename(&live, displaced.join(&path)).map_err(|e| e.to_string())?;
                moved.push(path);
            }
            for path in new_paths {
                let live = self.data_dir.join(&path);
                if live.try_exists().map_err(|e| e.to_string())? {
                    return Err(format!("Restore target already exists: {}", live.display()));
                }
                fs::rename(workspace.join(&path), &live).map_err(|e| e.to_string())?;
                installed.push(path);
            }
            if extracted.has_plugins() {
                self.translate.reload_from_disk()?;
            }
            let mut restored_images = 0;
            if extracted.has_clipboard_db {
                let images = workspace.join("clipboard_images");
                let source = (extracted.image_files > 0).then_some(images.as_path());
                restored_images = self.clipboard.restore_database_from(&restored_db, source)?;
            }
            if let Some(settings) = settings {
                let clipboard = settings.clipboard.clone();
                self.settings.replace_loaded(settings);
                let _ = self
                    .clipboard
                    .apply_restored_settings(&clipboard, extracted.has_clipboard_db);
            }
            if let Some(shortcuts) = shortcuts {
                self.shortcuts.replace_loaded(shortcuts);
            }
            Ok(BackupRestoreResult {
                restored_settings: extracted.has_app_settings,
                restored_shortcuts: extracted.has_shortcuts,
                restored_plugins: extracted.has_plugins(),
                restored_clipboard: extracted.has_clipboard_db,
                restored_images,
                safety_path: Some(safety.to_string_lossy().into_owned()),
            })
        })();

        result.map_err(|error| {
            let mut rollback_errors = Vec::new();
            for path in installed.into_iter().rev() {
                if let Err(error) = fs::remove_file(self.data_dir.join(&path)) {
                    rollback_errors.push(format!("{}: {error}", path.display()));
                }
            }
            for path in moved.into_iter().rev() {
                if let Err(error) = fs::rename(displaced.join(&path), self.data_dir.join(&path)) {
                    rollback_errors.push(format!("{}: {error}", path.display()));
                }
            }
            if extracted.has_plugins() {
                rollback_errors.extend(self.translate.reload_from_disk().err());
            }
            if rollback_errors.is_empty() {
                error
            } else {
                format!(
                    "{error}. Restore rollback failed: {}. Safety snapshot: {}",
                    rollback_errors.join(", "),
                    safety.display()
                )
            }
        })
    }

    /// Publishes a complete safety snapshot before making any changes to live data.
    fn save_restore_safety(&self, workspace: &Path) -> Result<PathBuf, String> {
        let staged = workspace.join("safety");
        fs::create_dir_all(staged.join("plugins")).map_err(|e| e.to_string())?;
        for name in ["app_settings.json", "shortcuts.json", "plugin_state.json"] {
            let src = self.data_dir.join(name);
            if src.is_file() {
                fs::copy(&src, staged.join(name)).map_err(|e| e.to_string())?;
            }
        }
        let plugins = self.data_dir.join("plugins");
        if plugins.exists() {
            for name in filenames_in(&plugins).map_err(|e| e.to_string())? {
                fs::copy(plugins.join(&name), staged.join("plugins").join(name))
                    .map_err(|e| e.to_string())?;
            }
        }
        self.clipboard.snapshot_for_restore(&staged)?;

        let dir = self.data_dir.join("restore_safety");
        let previous = self
            .data_dir
            .join(format!(".restore_safety_{}", unique_stamp()));
        let had_previous = dir.try_exists().map_err(|e| e.to_string())?;
        if had_previous {
            fs::rename(&dir, &previous).map_err(|e| format!("Failed to move old snapshot: {e}"))?;
        }
        if let Err(e) = fs::rename(&staged, &dir) {
            if had_previous && fs::rename(&previous, &dir).is_err() {
                return Err(format!(
                    "Failed to save snapshot: {e}. Previous snapshot: {}",
                    previous.display()
                ));
            }
            return Err(format!("Failed to save snapshot: {e}"));
        }
        if had_previous {
            let _ = fs::remove_dir_all(previous);
        }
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

fn filenames_in(dir: &Path) -> std::io::Result<Vec<std::ffi::OsString>> {
    let mut files = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        if entry.path().is_file() {
            files.push(entry.file_name());
        }
    }
    Ok(files)
}

fn unique_stamp() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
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

#[cfg(test)]
mod restore_tests {
    use super::*;
    use crate::clipboard::{ClipQuery, ClipboardStore};

    #[test]
    fn failed_restore_preserves_live_data_and_can_be_retried() {
        let root = std::env::temp_dir().join(format!("pinclip-restore-test-{}", unique_stamp()));
        let live = root.join("live");
        let source = root.join("source");
        let rgba = [42, 10, 0, 255];
        let mut old = ClipboardStore::open(&live).unwrap();
        let (id, _) = old.upsert_image(1, 1, &rgba, None).unwrap();
        let image = old.list(&ClipQuery::default()).unwrap().remove(0);
        let image_path = PathBuf::from(image.image_path.unwrap());
        let old_png = fs::read(&image_path).unwrap();
        old.upsert_text("old clipboard entry", None).unwrap();
        drop(old);

        let mut new = ClipboardStore::open(&source).unwrap();
        new.upsert_image(1, 1, &rgba, None).unwrap();
        new.upsert_text("restored clipboard entry", None).unwrap();
        let valid_db = root.join("valid.db");
        new.vacuum_into(&valid_db).unwrap();
        drop(new);
        let malformed_db = root.join("malformed.db");
        rusqlite::Connection::open(&malformed_db)
            .unwrap()
            .execute_batch("CREATE TABLE clipboard_items (id INTEGER PRIMARY KEY)")
            .unwrap();
        let restored_settings = settings::AppSettings {
            language: "zh-CN".into(),
            clipboard: settings::ClipboardSettings {
                max_items: 1,
                ..Default::default()
            },
            ..Default::default()
        };
        fs::write(
            source.join("app_settings.json"),
            serde_json::to_vec(&restored_settings).unwrap(),
        )
        .unwrap();
        fs::create_dir(source.join("plugins")).unwrap();
        fs::write(source.join("plugins/new.json"), "{}").unwrap();
        fs::write(source.join("plugins/RENAMED.json"), r#"{"version":2}"#).unwrap();

        let core = PinClipCore::new(&live).unwrap();
        fs::write(live.join("plugins/old.json"), "{}").unwrap();
        fs::write(live.join("plugins/renamed.json"), r#"{"version":1}"#).unwrap();
        core.settings.set_language("en").unwrap();
        let old_settings = fs::read(live.join("app_settings.json")).unwrap();
        let failed_workspace = root.join("failed");
        fs::create_dir(&failed_workspace).unwrap();
        let (bad_zip, _) = backup::build_archive(&source, &malformed_db, true, "test").unwrap();
        let error = core
            .apply_restored_backup(&bad_zip, &failed_workspace)
            .unwrap_err();
        assert!(error.contains("Failed to restore clipboard items"), "{error}");
        assert_eq!(core.settings.get_all().language, "en");
        assert_eq!(
            fs::read(live.join("app_settings.json")).unwrap(),
            old_settings
        );
        assert_eq!(fs::read(&image_path).unwrap(), old_png);
        assert_eq!(fs::read_dir(live.join("clipboard_images")).unwrap().count(), 2);
        assert!(live.join("plugins/old.json").is_file());
        assert!(!live.join("plugins/new.json").exists());
        assert_eq!(
            fs::read_to_string(live.join("plugins/renamed.json")).unwrap(),
            r#"{"version":1}"#
        );
        assert!(core
            .clipboard
            .list(&ClipQuery::default())
            .unwrap()
            .iter()
            .any(|item| item.content == "old clipboard entry"));

        let retry_workspace = root.join("retry");
        fs::create_dir(&retry_workspace).unwrap();
        let (good_zip, _) = backup::build_archive(&source, &valid_db, true, "test").unwrap();
        let result = core.apply_restored_backup(&good_zip, &retry_workspace).unwrap();
        assert_eq!(result.restored_images, 2);
        assert_eq!(core.settings.get_all().language, "zh-CN");
        assert!(live.join("plugins/new.json").is_file());
        assert!(!live.join("plugins/old.json").exists());
        let plugin_names = filenames_in(&live.join("plugins")).unwrap();
        assert!(plugin_names.iter().any(|name| name == "RENAMED.json"));
        assert!(!plugin_names.iter().any(|name| name == "renamed.json"));
        let items = core.clipboard.list(&ClipQuery::default()).unwrap();
        assert!(items.iter().any(|item| item.content == "restored clipboard entry"));
        let image = items.iter().find(|item| item.id == id).unwrap();
        let restored_path = Path::new(image.image_path.as_deref().unwrap());
        assert_ne!(restored_path, image_path);
        assert_eq!(fs::read(restored_path).unwrap(), old_png);
        let saved = PathBuf::from(result.safety_path.unwrap());
        assert!(saved.join("clipboard.db").is_file());
        let saved_image = saved.join("clipboard_images").join(image_path.file_name().unwrap());
        assert_eq!(fs::read(saved_image).unwrap(), old_png);
        drop(core);
        fs::remove_dir_all(root).unwrap();
    }
}
