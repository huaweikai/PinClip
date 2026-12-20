//! Manual backup & restore (WebDAV or iCloud Drive on macOS): zip archive of
//! settings/plugins/clipboard data, optional AES-256-GCM encryption with a
//! passphrase, and minimal WebDAV / iCloud Drive transports.

use std::fs;
use std::io::{Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, RwLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use aes_gcm::aead::rand_core::RngCore;
use aes_gcm::aead::{Aead, KeyInit, OsRng};
use aes_gcm::{Aes256Gcm, Nonce};
use hmac::{Hmac, Mac};
use reqwest::{Client, Method, StatusCode, Url};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

pub const REMOTE_FILE_NAME: &str = "pinclip-backup.pcb";
pub const PROVIDER_WEBDAV: &str = "webdav";
pub const PROVIDER_ICLOUD: &str = "icloud";
const ICLOUD_UNAVAILABLE: &str =
    "iCloud Drive is not available; enable iCloud Drive in System Settings first";
const MAGIC: &[u8; 8] = b"PCBAK001";
const FLAG_PLAIN: u8 = 0;
const FLAG_ENCRYPTED: u8 = 1;
const SALT_LEN: usize = 16;
const NONCE_LEN: usize = 12;
const PBKDF2_ITERATIONS: u32 = 120_000;
const MAX_ENTRY_BYTES: u64 = 1024 * 1024 * 1024;
const MAX_TOTAL_BYTES: u64 = 4 * 1024 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BackupConfig {
    /// Backup provider: `"webdav"` (default) or `"icloud"`. Kept as a plain
    /// string so unknown values never fail deserialization of the whole config.
    #[serde(default = "default_provider")]
    pub provider: String,
    /// WebDAV root URL, e.g. `https://dav.example.com/dav/`.
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub password: String,
    /// Remote folder (relative to `url`) that holds the backup file.
    #[serde(default = "default_remote_dir")]
    pub remote_dir: String,
    #[serde(default)]
    pub include_images: bool,
    /// Persist the backup passphrase in OS secure storage (Keychain / DPAPI).
    #[serde(default)]
    pub save_passphrase: bool,
    #[serde(default)]
    pub auto_enabled: bool,
    #[serde(default = "default_auto_interval_minutes")]
    pub auto_interval_minutes: u32,
    #[serde(default = "default_version_count")]
    pub version_count: u32,
}

pub const MIN_AUTO_INTERVAL_MINUTES: u32 = 15;
pub const MAX_AUTO_INTERVAL_MINUTES: u32 = 7 * 24 * 60;
pub const MAX_VERSION_COUNT: u32 = 50;
pub const DEFAULT_AUTO_INTERVAL_MINUTES: u32 = 1440;
pub const DEFAULT_VERSION_COUNT: u32 = 5;

fn default_auto_interval_minutes() -> u32 {
    DEFAULT_AUTO_INTERVAL_MINUTES
}

fn default_version_count() -> u32 {
    DEFAULT_VERSION_COUNT
}

fn default_provider() -> String {
    PROVIDER_WEBDAV.to_string()
}

fn default_remote_dir() -> String {
    "PinClip".to_string()
}

impl Default for BackupConfig {
    fn default() -> Self {
        Self {
            provider: default_provider(),
            url: String::new(),
            username: String::new(),
            password: String::new(),
            remote_dir: default_remote_dir(),
            include_images: false,
            save_passphrase: false,
            auto_enabled: false,
            auto_interval_minutes: default_auto_interval_minutes(),
            version_count: default_version_count(),
        }
    }
}

impl BackupConfig {
    pub fn is_icloud(&self) -> bool {
        self.provider == PROVIDER_ICLOUD
    }

    fn normalize(&mut self) {
        let provider = self.provider.trim().to_ascii_lowercase();
        self.provider = if provider == PROVIDER_ICLOUD {
            PROVIDER_ICLOUD.to_string()
        } else {
            PROVIDER_WEBDAV.to_string()
        };
        self.url = self.url.trim().to_string();
        self.username = self.username.trim().to_string();
        self.remote_dir = self.remote_dir.trim().trim_matches('/').to_string();
        if self.remote_dir.is_empty() {
            self.remote_dir = default_remote_dir();
        }
        self.auto_interval_minutes = self
            .auto_interval_minutes
            .clamp(MIN_AUTO_INTERVAL_MINUTES, MAX_AUTO_INTERVAL_MINUTES);
        self.version_count = self.version_count.min(MAX_VERSION_COUNT);
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.is_icloud() {
            return Ok(());
        }
        let url = self.url.trim();
        if url.is_empty() {
            return Err("WebDAV server URL is empty".to_string());
        }
        let parsed = Url::parse(url).map_err(|_| "Invalid WebDAV server URL".to_string())?;
        if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none() {
            return Err("WebDAV server URL must start with http:// or https://".to_string());
        }
        Ok(())
    }
}

/// Result of the most recent backup attempts; persisted in `backup_state.json`
/// (never contains secrets).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct BackupState {
    #[serde(default)]
    pub last_success_at_ms: Option<i64>,
    #[serde(default)]
    pub last_fingerprint: Option<String>,
    #[serde(default)]
    pub last_attempt_at_ms: Option<i64>,
    #[serde(default)]
    pub last_error: Option<String>,
    #[serde(default)]
    pub last_error_at_ms: Option<i64>,
}

/// After a failed auto backup attempt, wait this long before retrying.
pub const AUTO_BACKUP_RETRY_COOLDOWN_MS: i64 = 30 * 60 * 1000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AutoDecision {
    Due,
    Skip(&'static str),
}

/// Pure auto-backup decision: enabled, interval elapsed since last success,
/// failure cooldown passed, and the data fingerprint changed.
pub fn auto_decision(
    cfg: &BackupConfig,
    state: &BackupState,
    now_ms: i64,
    current_fingerprint: &str,
) -> AutoDecision {
    if !cfg.auto_enabled {
        return AutoDecision::Skip("disabled");
    }
    if cfg.validate().is_err() {
        return AutoDecision::Skip("config_invalid");
    }
    let interval_ms = i64::from(cfg.auto_interval_minutes.max(1)) * 60_000;
    if let Some(last) = state.last_success_at_ms {
        if now_ms.saturating_sub(last) < interval_ms {
            return AutoDecision::Skip("not_due");
        }
    }
    let last_ok = state.last_success_at_ms.unwrap_or(0);
    if let Some(err_at) = state.last_error_at_ms {
        if err_at > last_ok && now_ms.saturating_sub(err_at) < AUTO_BACKUP_RETRY_COOLDOWN_MS {
            return AutoDecision::Skip("cooldown");
        }
    }
    if state.last_fingerprint.as_deref() == Some(current_fingerprint) {
        return AutoDecision::Skip("unchanged");
    }
    AutoDecision::Due
}

/// Persists the non-secret backup settings plus credentials in
/// `backup_config.json` (0600 on Unix). The encryption passphrase is only
/// persisted through OS secure storage when `save_passphrase` is enabled.
pub struct BackupManager {
    config_path: PathBuf,
    config: RwLock<BackupConfig>,
    state_path: PathBuf,
    state: Mutex<BackupState>,
    run_lock: Mutex<()>,
}

impl BackupManager {
    pub fn new(data_dir: &Path) -> Result<Arc<Self>, String> {
        fs::create_dir_all(data_dir).map_err(|e| format!("Failed to create data dir: {e}"))?;
        let config_path = data_dir.join("backup_config.json");
        let mut config = fs::read_to_string(&config_path)
            .ok()
            .and_then(|s| serde_json::from_str::<BackupConfig>(&s).ok())
            .unwrap_or_default();
        config.normalize();
        let state_path = data_dir.join("backup_state.json");
        let state = fs::read_to_string(&state_path)
            .ok()
            .and_then(|s| serde_json::from_str::<BackupState>(&s).ok())
            .unwrap_or_default();
        Ok(Arc::new(Self {
            config_path,
            config: RwLock::new(config),
            state_path,
            state: Mutex::new(state),
            run_lock: Mutex::new(()),
        }))
    }

    pub fn get_config(&self) -> BackupConfig {
        self.config
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn save_config(&self, mut next: BackupConfig) -> Result<BackupConfig, String> {
        next.normalize();
        let json = serde_json::to_string_pretty(&next)
            .map_err(|e| format!("Failed to serialize backup settings: {e}"))?;
        fs::write(&self.config_path, json)
            .map_err(|e| format!("Failed to save backup settings: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&self.config_path, fs::Permissions::from_mode(0o600));
        }
        if let Ok(mut guard) = self.config.write() {
            *guard = next.clone();
        }
        Ok(next)
    }

    pub fn state(&self) -> BackupState {
        self.state
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn update_state<F: FnOnce(&mut BackupState)>(&self, f: F) {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        f(&mut guard);
        if let Ok(json) = serde_json::to_string_pretty(&*guard) {
            if fs::write(&self.state_path, json).is_ok() {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = fs::set_permissions(
                        &self.state_path,
                        fs::Permissions::from_mode(0o600),
                    );
                }
            }
        }
    }

    /// Blocks until no other backup is running.
    pub fn lock_run(&self) -> MutexGuard<'_, ()> {
        self.run_lock.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Returns `None` when another backup is already in progress.
    pub fn try_lock_run(&self) -> Option<MutexGuard<'_, ()>> {
        self.run_lock.try_lock().ok()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BackupManifest {
    format_version: u32,
    app_version: String,
    created_at: i64,
    platform: String,
    include_images: bool,
}

#[derive(Debug, Clone, Default)]
pub struct ExtractedBackup {
    pub has_app_settings: bool,
    pub has_shortcuts: bool,
    pub has_plugin_state: bool,
    pub has_plugin_files: bool,
    pub has_clipboard_db: bool,
    pub image_files: usize,
}

impl ExtractedBackup {
    pub fn has_plugins(&self) -> bool {
        self.has_plugin_state || self.has_plugin_files
    }

    pub fn has_anything(&self) -> bool {
        self.has_app_settings
            || self.has_shortcuts
            || self.has_plugins()
            || self.has_clipboard_db
            || self.image_files > 0
    }
}

// MARK: - Archive

fn add_zip_file(
    zip: &mut ZipWriter<Cursor<Vec<u8>>>,
    name: &str,
    data: &[u8],
) -> Result<(), String> {
    let options = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .unix_permissions(0o644);
    zip.start_file(name, options)
        .map_err(|e| format!("Failed to add {name} to archive: {e}"))?;
    zip.write_all(data)
        .map_err(|e| format!("Failed to write {name} to archive: {e}"))?;
    Ok(())
}

fn sorted_files(dir: &Path, extension: Option<&str>) -> Vec<(String, PathBuf)> {
    let mut files = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if let Some(ext) = extension {
                if !name.to_ascii_lowercase().ends_with(ext) {
                    continue;
                }
            }
            files.push((name, path));
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    files
}

/// Builds the backup zip in memory. `db_snapshot_path` must point at a consistent
/// clipboard database snapshot produced by `ClipboardManager::snapshot_database_to`.
pub fn build_archive(
    data_dir: &Path,
    db_snapshot_path: &Path,
    include_images: bool,
    app_version: &str,
) -> Result<(Vec<u8>, usize), String> {
    let zip = ZipWriter::new(Cursor::new(Vec::new()));
    let mut zip = zip;
    let manifest = BackupManifest {
        format_version: 1,
        app_version: app_version.to_string(),
        created_at: now_millis(),
        platform: std::env::consts::OS.to_string(),
        include_images,
    };
    let manifest_json = serde_json::to_string_pretty(&manifest).map_err(|e| e.to_string())?;
    add_zip_file(&mut zip, "manifest.json", manifest_json.as_bytes())?;

    for name in ["app_settings.json", "shortcuts.json", "plugin_state.json"] {
        if let Ok(bytes) = fs::read(data_dir.join(name)) {
            add_zip_file(&mut zip, name, &bytes)?;
        }
    }

    for (name, path) in sorted_files(&data_dir.join("plugins"), Some(".json")) {
        if let Ok(bytes) = fs::read(&path) {
            add_zip_file(&mut zip, &format!("plugins/{name}"), &bytes)?;
        }
    }

    let db_bytes =
        fs::read(db_snapshot_path).map_err(|e| format!("Failed to read database snapshot: {e}"))?;
    add_zip_file(&mut zip, "clipboard.db", &db_bytes)?;

    let mut image_count = 0usize;
    if include_images {
        for (name, path) in sorted_files(&data_dir.join("clipboard_images"), None) {
            if let Ok(bytes) = fs::read(&path) {
                add_zip_file(&mut zip, &format!("clipboard_images/{name}"), &bytes)?;
                image_count += 1;
            }
        }
    }

    let cursor = zip.finish().map_err(|e| format!("Failed to finalize archive: {e}"))?;
    Ok((cursor.into_inner(), image_count))
}

fn allowed_entry(rel: &str) -> bool {
    match rel {
        "manifest.json" | "app_settings.json" | "shortcuts.json" | "plugin_state.json"
        | "clipboard.db" => true,
        _ => {
            if let Some(name) = rel.strip_prefix("plugins/") {
                return !name.is_empty() && !name.contains('/') && name.ends_with(".json");
            }
            if let Some(name) = rel.strip_prefix("clipboard_images/") {
                return !name.is_empty() && !name.contains('/');
            }
            false
        }
    }
}

/// Extracts allow-listed backup entries into `dest_dir`.
pub fn extract_archive(zip_bytes: &[u8], dest_dir: &Path) -> Result<ExtractedBackup, String> {
    let mut archive = ZipArchive::new(Cursor::new(zip_bytes))
        .map_err(|_| "Backup file is corrupted or not a valid PinClip backup".to_string())?;
    fs::create_dir_all(dest_dir)
        .map_err(|e| format!("Failed to create restore workspace: {e}"))?;

    let mut info = ExtractedBackup::default();
    let mut total_bytes = 0u64;

    for index in 0..archive.len() {
        let mut file = archive
            .by_index(index)
            .map_err(|e| format!("Failed to read backup entry: {e}"))?;
        let Some(rel) = file
            .enclosed_name()
            .map(|path| path.to_string_lossy().replace('\\', "/"))
        else {
            continue;
        };
        if file.is_dir() || !allowed_entry(&rel) {
            continue;
        }
        if file.size() > MAX_ENTRY_BYTES {
            return Err(format!("Backup entry is too large: {rel}"));
        }
        let mut bytes = Vec::with_capacity(file.size() as usize);
        file.read_to_end(&mut bytes)
            .map_err(|e| format!("Failed to extract {rel}: {e}"))?;
        total_bytes += bytes.len() as u64;
        if total_bytes > MAX_TOTAL_BYTES {
            return Err("Backup archive is too large".to_string());
        }
        let target = dest_dir.join(&rel);
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create restore directories: {e}"))?;
        }
        fs::write(&target, &bytes).map_err(|e| format!("Failed to write {rel}: {e}"))?;

        match rel.as_str() {
            "app_settings.json" => info.has_app_settings = true,
            "shortcuts.json" => info.has_shortcuts = true,
            "plugin_state.json" => info.has_plugin_state = true,
            "clipboard.db" => info.has_clipboard_db = true,
            _ if rel.starts_with("plugins/") => info.has_plugin_files = true,
            _ if rel.starts_with("clipboard_images/") => info.image_files += 1,
            _ => {}
        }
    }

    Ok(info)
}

// MARK: - Encryption container

/// Wraps zip bytes in the backup container; encrypts with AES-256-GCM when a
/// passphrase is given.
pub fn pack_backup(zip_bytes: &[u8], passphrase: Option<&str>) -> Result<Vec<u8>, String> {
    let passphrase = passphrase.map(str::trim).filter(|s| !s.is_empty());
    match passphrase {
        None => {
            let mut out = Vec::with_capacity(MAGIC.len() + 1 + zip_bytes.len());
            out.extend_from_slice(MAGIC);
            out.push(FLAG_PLAIN);
            out.extend_from_slice(zip_bytes);
            Ok(out)
        }
        Some(pass) => {
            let mut salt = [0u8; SALT_LEN];
            let mut nonce = [0u8; NONCE_LEN];
            OsRng.fill_bytes(&mut salt);
            OsRng.fill_bytes(&mut nonce);
            let key = pbkdf2_hmac_sha256(pass.as_bytes(), &salt, PBKDF2_ITERATIONS, 32);
            let cipher = Aes256Gcm::new_from_slice(&key).map_err(|e| e.to_string())?;
            let ciphertext = cipher
                .encrypt(Nonce::from_slice(&nonce), zip_bytes)
                .map_err(|_| "Failed to encrypt backup".to_string())?;
            let mut out = Vec::with_capacity(MAGIC.len() + 1 + SALT_LEN + NONCE_LEN + ciphertext.len());
            out.extend_from_slice(MAGIC);
            out.push(FLAG_ENCRYPTED);
            out.extend_from_slice(&salt);
            out.extend_from_slice(&nonce);
            out.extend_from_slice(&ciphertext);
            Ok(out)
        }
    }
}

/// Reverses `pack_backup`; requires the passphrase for encrypted backups.
pub fn unpack_backup(payload: &[u8], passphrase: Option<&str>) -> Result<Vec<u8>, String> {
    if payload.len() < MAGIC.len() + 1 || &payload[..MAGIC.len()] != MAGIC {
        return Err("Backup file is not a valid PinClip backup".to_string());
    }
    let flag = payload[MAGIC.len()];
    let rest = &payload[MAGIC.len() + 1..];
    match flag {
        FLAG_PLAIN => Ok(rest.to_vec()),
        FLAG_ENCRYPTED => {
            if rest.len() < SALT_LEN + NONCE_LEN + 16 {
                return Err("Backup file is corrupted".to_string());
            }
            let salt = &rest[..SALT_LEN];
            let nonce = &rest[SALT_LEN..SALT_LEN + NONCE_LEN];
            let ciphertext = &rest[SALT_LEN + NONCE_LEN..];
            let pass = passphrase
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "This backup is encrypted; enter the backup passphrase".to_string())?;
            let key = pbkdf2_hmac_sha256(pass.as_bytes(), salt, PBKDF2_ITERATIONS, 32);
            let cipher = Aes256Gcm::new_from_slice(&key).map_err(|e| e.to_string())?;
            cipher
                .decrypt(Nonce::from_slice(nonce), ciphertext)
                .map_err(|_| "Wrong passphrase or backup file is corrupted".to_string())
        }
        _ => Err("Unsupported backup format version".to_string()),
    }
}

fn pbkdf2_hmac_sha256(password: &[u8], salt: &[u8], iterations: u32, dk_len: usize) -> Vec<u8> {
    type HmacSha256 = Hmac<Sha256>;
    let mut derived = Vec::with_capacity(dk_len);
    let mut block_index: u32 = 1;
    while derived.len() < dk_len {
        let mut mac = <HmacSha256 as Mac>::new_from_slice(password)
            .expect("HMAC accepts keys of any length");
        mac.update(salt);
        mac.update(&block_index.to_be_bytes());
        let mut u = mac.finalize().into_bytes();
        let mut t = u;
        for _ in 1..iterations {
            let mut mac = <HmacSha256 as Mac>::new_from_slice(password)
                .expect("HMAC accepts keys of any length");
            mac.update(&u);
            u = mac.finalize().into_bytes();
            for (acc, byte) in t.iter_mut().zip(u.iter()) {
                *acc ^= *byte;
            }
        }
        derived.extend_from_slice(&t);
        block_index += 1;
    }
    derived.truncate(dk_len);
    derived
}

// MARK: - WebDAV client

fn collection_url(base: &Url, parts: &[String]) -> Result<Url, String> {
    let mut url = base.clone();
    url.set_query(None);
    url.set_fragment(None);
    {
        let mut segments = url
            .path_segments_mut()
            .map_err(|_| "Invalid WebDAV server URL".to_string())?;
        segments.pop_if_empty();
        for part in parts {
            segments.push(part);
        }
        segments.push("");
    }
    Ok(url)
}

fn remote_dir_parts(cfg: &BackupConfig) -> Vec<String> {
    cfg.remote_dir
        .split(['/', '\\'])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn remote_urls(cfg: &BackupConfig, file_name: &str) -> Result<(Vec<Url>, Url), String> {
    cfg.validate()?;
    let base = Url::parse(cfg.url.trim()).map_err(|_| "Invalid WebDAV server URL".to_string())?;
    let parts = remote_dir_parts(cfg);
    let mut dirs = Vec::with_capacity(parts.len());
    for len in 1..=parts.len() {
        dirs.push(collection_url(&base, &parts[..len])?);
    }
    let mut file_url = collection_url(&base, &parts)?;
    {
        let mut segments = file_url
            .path_segments_mut()
            .map_err(|_| "Invalid WebDAV server URL".to_string())?;
        segments.pop_if_empty();
        segments.push(file_name);
    }
    Ok((dirs, file_url))
}

fn http_client() -> Result<Client, String> {
    Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(300))
        .build()
        .map_err(|e| format!("Failed to initialize HTTP client: {e}"))
}

fn apply_auth(
    builder: reqwest::RequestBuilder,
    cfg: &BackupConfig,
) -> reqwest::RequestBuilder {
    if cfg.password.is_empty() {
        builder.basic_auth(&cfg.username, Option::<&str>::None)
    } else {
        builder.basic_auth(&cfg.username, Some(&cfg.password))
    }
}

fn status_error(action: &str, status: StatusCode, body: &str) -> String {
    let hint = match status.as_u16() {
        401 | 403 => "authentication failed, check username/password",
        404 => "not found",
        507 => "server storage is full",
        _ => "server rejected the request",
    };
    let snippet: String = body.trim().chars().take(160).collect();
    if snippet.is_empty() {
        format!("{action} failed: {} {hint}", status.as_u16())
    } else {
        format!("{action} failed: {} {hint} ({snippet})", status.as_u16())
    }
}

async fn ensure_remote_dirs(
    client: &Client,
    cfg: &BackupConfig,
    dirs: &[Url],
) -> Result<(), String> {
    for dir in dirs {
        let resp = apply_auth(client.request(Method::from_bytes(b"MKCOL").unwrap(), dir.clone()), cfg)
            .send()
            .await
            .map_err(|e| format!("Failed to reach WebDAV server: {e}"))?;
        let status = resp.status();
        // 405 = collection already exists; a few servers answer 301/409 for existing dirs.
        if status.is_success()
            || matches!(status.as_u16(), 301 | 405 | 409)
        {
            continue;
        }
        let body = resp.text().await.unwrap_or_default();
        return Err(status_error("Creating remote folder", status, &body));
    }
    Ok(())
}

pub async fn webdav_upload(
    cfg: &BackupConfig,
    file_name: &str,
    data: &[u8],
) -> Result<(), String> {
    let (dirs, file_url) = remote_urls(cfg, file_name)?;
    let client = http_client()?;
    ensure_remote_dirs(&client, cfg, &dirs).await?;
    let resp = apply_auth(client.put(file_url).body(data.to_vec()), cfg)
        .header(reqwest::header::CONTENT_TYPE, "application/octet-stream")
        .send()
        .await
        .map_err(|e| format!("Upload failed: {e}"))?;
    if resp.status().is_success() {
        return Ok(());
    }
    let status = resp.status();
    let body = resp.text().await.unwrap_or_default();
    Err(status_error("Upload", status, &body))
}

pub async fn webdav_download(cfg: &BackupConfig, file_name: &str) -> Result<Vec<u8>, String> {
    let (_dirs, file_url) = remote_urls(cfg, file_name)?;
    let client = http_client()?;
    let resp = apply_auth(client.get(file_url), cfg)
        .send()
        .await
        .map_err(|e| format!("Download failed: {e}"))?;
    let status = resp.status();
    if status == StatusCode::NOT_FOUND {
        return Err("No backup found on the WebDAV server; run a backup first".to_string());
    }
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(status_error("Download", status, &body));
    }
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| format!("Failed to read backup download: {e}"))?;
    Ok(bytes.to_vec())
}

// MARK: - iCloud Drive transport (macOS)

#[derive(Debug, Clone, Serialize)]
pub struct IcloudStatus {
    pub available: bool,
    pub dir: String,
}

#[cfg(target_os = "macos")]
fn host_icloud_root() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").map(PathBuf::from)?;
    Some(
        home.join("Library")
            .join("Mobile Documents")
            .join("com~apple~CloudDocs"),
    )
}

#[cfg(not(target_os = "macos"))]
fn host_icloud_root() -> Option<PathBuf> {
    None
}

/// `remote_dir` reused as the folder below iCloud Drive, sanitized into safe
/// path components (no empty, `.` or `..` segments, no separators).
fn icloud_subdir(remote_dir: &str) -> PathBuf {
    let parts: Vec<&str> = remote_dir
        .split(['/', '\\'])
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "." && *s != "..")
        .collect();
    if parts.is_empty() {
        PathBuf::from(default_remote_dir())
    } else {
        parts.iter().collect()
    }
}

pub fn icloud_status(remote_dir: &str) -> IcloudStatus {
    match host_icloud_root() {
        Some(root) => IcloudStatus {
            available: root.is_dir(),
            dir: root.join(icloud_subdir(remote_dir)).to_string_lossy().to_string(),
        },
        None => IcloudStatus {
            available: false,
            dir: String::new(),
        },
    }
}

/// Returns the host iCloud Drive root, or a user-facing error when iCloud Drive
/// is unsupported or disabled.
pub fn available_icloud_root() -> Result<PathBuf, String> {
    let root = host_icloud_root().ok_or_else(|| ICLOUD_UNAVAILABLE.to_string())?;
    if !root.is_dir() {
        return Err(ICLOUD_UNAVAILABLE.to_string());
    }
    Ok(root)
}

/// Writes the backup atomically (temp file + rename) below `root`.
pub fn icloud_upload(
    root: &Path,
    remote_dir: &str,
    file_name: &str,
    data: &[u8],
) -> Result<(), String> {
    let dir = root.join(icloud_subdir(remote_dir));
    fs::create_dir_all(&dir)
        .map_err(|e| format!("Failed to create iCloud backup folder: {e}"))?;
    let target = dir.join(file_name);
    let tmp = dir.join(format!("{file_name}.tmp-{}", now_millis()));
    if let Err(e) = fs::write(&tmp, data) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("Failed to write iCloud backup: {e}"));
    }
    if let Err(e) = fs::rename(&tmp, &target) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("Failed to finalize iCloud backup: {e}"));
    }
    Ok(())
}

pub fn icloud_download(root: &Path, remote_dir: &str, file_name: &str) -> Result<Vec<u8>, String> {
    let path = root.join(icloud_subdir(remote_dir)).join(file_name);
    if !path.is_file() {
        return Err("No iCloud backup found; run a backup first".to_string());
    }
    fs::read(&path).map_err(|e| format!("Failed to read iCloud backup: {e}"))
}

// MARK: - Versioning & change fingerprint

#[derive(Debug, Clone)]
pub struct RemoteEntry {
    pub name: String,
    pub size: Option<u64>,
}

/// Timestamped history file name (UTC), e.g. `pinclip-backup-20261220-083000.pcb`.
pub fn version_file_name(now_secs: i64) -> String {
    let dt = chrono::DateTime::from_timestamp(now_secs, 0)
        .unwrap_or(chrono::DateTime::<chrono::Utc>::UNIX_EPOCH);
    format!("pinclip-backup-{}.pcb", dt.format("%Y%m%d-%H%M%S"))
}

/// Parses a versioned backup name back into its UTC creation timestamp (seconds).
pub fn parse_version_timestamp(name: &str) -> Option<i64> {
    let core = name.strip_prefix("pinclip-backup-")?.strip_suffix(".pcb")?;
    let bytes = core.as_bytes();
    if bytes.len() != 15 || bytes[8] != b'-' {
        return None;
    }
    if !bytes
        .iter()
        .enumerate()
        .all(|(i, b)| i == 8 || b.is_ascii_digit())
    {
        return None;
    }
    let naive = chrono::NaiveDateTime::parse_from_str(core, "%Y%m%d-%H%M%S").ok()?;
    Some(naive.and_utc().timestamp())
}

/// Whitelist of file names the backup code will ever read, list or delete.
pub fn is_valid_backup_name(name: &str) -> bool {
    name == REMOTE_FILE_NAME || parse_version_timestamp(name).is_some()
}

/// Oldest versioned files that exceed `keep`; the latest fixed file is never included.
pub fn versions_to_prune(entries: &[RemoteEntry], keep: u32) -> Vec<String> {
    let mut versions: Vec<(i64, String)> = entries
        .iter()
        .filter_map(|e| parse_version_timestamp(&e.name).map(|ts| (ts, e.name.clone())))
        .collect();
    versions.sort_by(|a, b| b.cmp(a));
    versions
        .into_iter()
        .skip(keep as usize)
        .map(|(_, name)| name)
        .collect()
}

/// Stable digest of everything a backup would capture. Cheap enough to compute
/// on every auto-backup tick: DB rows + tiny JSON files + image file listing.
pub fn data_fingerprint(data_dir: &Path, include_images: bool) -> Result<String, String> {
    use rusqlite::{Connection, OpenFlags};
    use sha2::{Digest, Sha256};

    let mut hasher = Sha256::new();
    hasher.update(b"pinclip.backup.fingerprint.v1\0");

    let db_path = data_dir.join("clipboard.db");
    if db_path.is_file() {
        let conn = Connection::open_with_flags(
            &db_path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .map_err(|e| format!("Failed to open clipboard db for fingerprint: {e}"))?;
        let _ = conn.busy_timeout(Duration::from_secs(3));
        let mut stmt = conn
            .prepare(
                "SELECT id, pinned, updated_at, length(content), COALESCE(image_path, '') FROM clipboard_items ORDER BY id",
            )
            .map_err(|e| format!("Failed to read clipboard items: {e}"))?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, String>(4)?,
                ))
            })
            .map_err(|e| e.to_string())?;
        for row in rows {
            let (id, pinned, updated_at, len, image_path) = row.map_err(|e| e.to_string())?;
            hasher.update(format!("ci|{id}|{pinned}|{updated_at}|{len}|{image_path}\n").as_bytes());
        }
        // translate_history can be missing on databases created by very old builds.
        if let Ok(mut stmt) = conn.prepare(
            "SELECT id, created_at, source_text, translated_text FROM translate_history ORDER BY id",
        ) {
            if let Ok(rows) = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                ))
            }) {
                for (id, created_at, source, translated) in rows.flatten() {
                    hasher.update(format!("th|{id}|{created_at}|{source}|{translated}\n").as_bytes());
                }
            }
        };
    } else {
        hasher.update(b"no-db\0");
    }

    for name in ["app_settings.json", "shortcuts.json", "plugin_state.json"] {
        hasher.update(name.as_bytes());
        hasher.update(b"\0");
        match fs::read(data_dir.join(name)) {
            Ok(bytes) => hasher.update(&bytes),
            Err(_) => hasher.update(b"<missing>"),
        }
        hasher.update(b"\0");
    }
    for (name, path) in sorted_files(&data_dir.join("plugins"), Some(".json")) {
        if let Ok(bytes) = fs::read(&path) {
            hasher.update(format!("p|{name}|{}|", bytes.len()).as_bytes());
            hasher.update(&bytes);
            hasher.update(b"\0");
        }
    }
    if include_images {
        for (name, path) in sorted_files(&data_dir.join("clipboard_images"), None) {
            let len = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
            hasher.update(format!("i|{name}|{len}\n").as_bytes());
        }
    }

    Ok(hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

// MARK: - Remote listing / deletion (WebDAV & iCloud Drive)

pub async fn webdav_list(cfg: &BackupConfig) -> Result<Vec<RemoteEntry>, String> {
    cfg.validate()?;
    let base = Url::parse(cfg.url.trim()).map_err(|_| "Invalid WebDAV server URL".to_string())?;
    let folder = collection_url(&base, &remote_dir_parts(cfg))?;
    let client = http_client()?;
    let resp = apply_auth(client.request(Method::from_bytes(b"PROPFIND").unwrap(), folder), cfg)
        .header("Depth", "1")
        .send()
        .await
        .map_err(|e| format!("Failed to list WebDAV backups: {e}"))?;
    let status = resp.status();
    if status == StatusCode::NOT_FOUND {
        return Ok(Vec::new());
    }
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(status_error("Listing backups", status, &body));
    }
    let body = resp
        .text()
        .await
        .map_err(|e| format!("Failed to read WebDAV listing: {e}"))?;
    Ok(parse_propfind_listing(&body))
}

/// Minimal namespace-agnostic PROPFIND parser: extracts `href` file names and
/// optional `getcontentlength` values from each response block.
fn parse_propfind_listing(xml: &str) -> Vec<RemoteEntry> {
    let lower = xml.to_ascii_lowercase();
    let mut entries: Vec<RemoteEntry> = Vec::new();
    let mut cursor = 0usize;
    while let Some(rel) = lower[cursor..].find("href>") {
        let href_start = cursor + rel + "href>".len();
        let Some(end_rel) = xml[href_start..].find('<') else {
            break;
        };
        let raw_href = xml[href_start..href_start + end_rel].trim();
        // Skip the closing tag (`</D:href>`) before scanning this response's props.
        let value_end = href_start + end_rel;
        let after_href_tag = xml[value_end..]
            .find('>')
            .map(|r| value_end + r + 1)
            .unwrap_or(value_end);
        let block_end = lower[after_href_tag..]
            .find("href>")
            .map(|r| after_href_tag + r)
            .unwrap_or(xml.len());
        let block = &lower[after_href_tag..block_end];
        let size = block.find("getcontentlength").and_then(|i| {
            let after = &block[i..];
            let gt = after.find('>')?;
            let rest = &after[gt + 1..];
            let lt = rest.find('<')?;
            rest[..lt].trim().parse::<u64>().ok()
        });
        let decoded = percent_decode(&xml_unescape(raw_href));
        let name = decoded
            .trim_end_matches('/')
            .rsplit('/')
            .next()
            .unwrap_or("")
            .to_string();
        if is_valid_backup_name(&name) && !entries.iter().any(|e| e.name == name) {
            entries.push(RemoteEntry { name, size });
        }
        cursor = block_end;
    }
    entries
}

fn xml_unescape(input: &str) -> String {
    input
        .replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

fn percent_decode(input: &str) -> String {
    fn hex(b: u8) -> Option<u8> {
        match b {
            b'0'..=b'9' => Some(b - b'0'),
            b'a'..=b'f' => Some(b - b'a' + 10),
            b'A'..=b'F' => Some(b - b'A' + 10),
            _ => None,
        }
    }
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                out.push(hi * 16 + lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

pub async fn webdav_delete(cfg: &BackupConfig, file_name: &str) -> Result<(), String> {
    if !is_valid_backup_name(file_name) {
        return Err("Invalid backup file name".to_string());
    }
    let (_dirs, file_url) = remote_urls(cfg, file_name)?;
    let client = http_client()?;
    let resp = apply_auth(client.delete(file_url), cfg)
        .send()
        .await
        .map_err(|e| format!("Failed to delete old backup: {e}"))?;
    let status = resp.status();
    if status.is_success() || status == StatusCode::NOT_FOUND {
        return Ok(());
    }
    let body = resp.text().await.unwrap_or_default();
    Err(status_error("Deleting old backup", status, &body))
}

pub fn icloud_list(root: &Path, remote_dir: &str) -> Result<Vec<RemoteEntry>, String> {
    let dir = root.join(icloud_subdir(remote_dir));
    let read = match fs::read_dir(&dir) {
        Ok(read) => read,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(format!("Failed to list iCloud backups: {e}")),
    };
    let mut entries = Vec::new();
    for entry in read.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !is_valid_backup_name(&name) {
            continue;
        }
        let size = entry.metadata().ok().map(|m| m.len());
        entries.push(RemoteEntry { name, size });
    }
    Ok(entries)
}

pub fn icloud_delete(root: &Path, remote_dir: &str, file_name: &str) -> Result<(), String> {
    if !is_valid_backup_name(file_name) {
        return Err("Invalid backup file name".to_string());
    }
    let path = root.join(icloud_subdir(remote_dir)).join(file_name);
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(format!("Failed to delete old iCloud backup: {e}")),
    }
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clipboard::ClipboardStore;
    use std::io::{BufRead, BufReader};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::thread;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("pinclip_backup_test_{name}_{}", now_millis()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn packs_plain_and_encrypted_payloads() {
        let zip = b"PK\x03\x04fake-zip-bytes".to_vec();

        let plain = pack_backup(&zip, None).unwrap();
        assert_eq!(unpack_backup(&plain, None).unwrap(), zip);
        // A blank passphrase means "not encrypted".
        let plain2 = pack_backup(&zip, Some("   ")).unwrap();
        assert_eq!(unpack_backup(&plain2, None).unwrap(), zip);

        let encrypted = pack_backup(&zip, Some("correct horse")).unwrap();
        assert_ne!(&encrypted[9..], zip.as_slice());
        assert!(unpack_backup(&encrypted, None).is_err());
        assert!(unpack_backup(&encrypted, Some("wrong")).is_err());
        assert_eq!(unpack_backup(&encrypted, Some("correct horse")).unwrap(), zip);

        let mut tampered = encrypted.clone();
        let last = tampered.len() - 1;
        tampered[last] ^= 0xFF;
        assert!(unpack_backup(&tampered, Some("correct horse")).is_err());
        assert!(unpack_backup(b"not-a-backup", None).is_err());
    }

    #[test]
    fn builds_and_extracts_archive_with_and_without_images() {
        let data = temp_dir("archive");
        fs::write(data.join("app_settings.json"), "{\"language\":\"auto\"}").unwrap();
        fs::write(
            data.join("shortcuts.json"),
            "{\"clipboard\":\"Alt+V\",\"screenshot\":\"Alt+A\",\"translate\":\"Alt+T\"}",
        )
        .unwrap();
        fs::write(data.join("plugin_state.json"), "{}").unwrap();
        fs::create_dir_all(data.join("plugins")).unwrap();
        fs::write(data.join("plugins/custom.json"), "{\"id\":\"custom\"}").unwrap();
        fs::create_dir_all(data.join("clipboard_images")).unwrap();
        fs::write(data.join("clipboard_images/abc.png"), [1u8, 2, 3]).unwrap();
        fs::write(data.join("clipboard_images/abc_thumb.png"), [4u8, 5]).unwrap();

        let snapshot = data.join("snapshot.db");
        {
            let store = ClipboardStore::open(&data).unwrap();
            store.vacuum_into(&snapshot).unwrap();
        }

        let (zip_with_images, image_count) = build_archive(&data, &snapshot, true, "0.2.0").unwrap();
        assert_eq!(image_count, 2);
        let out1 = temp_dir("extract1");
        let info1 = extract_archive(&zip_with_images, &out1).unwrap();
        assert!(info1.has_app_settings);
        assert!(info1.has_shortcuts);
        assert!(info1.has_plugin_state);
        assert!(info1.has_clipboard_db);
        assert_eq!(info1.image_files, 2);
        assert!(out1.join("plugins/custom.json").is_file());
        assert!(out1.join("clipboard_images/abc.png").is_file());

        let (zip_small, image_count_small) = build_archive(&data, &snapshot, false, "0.2.0").unwrap();
        assert_eq!(image_count_small, 0);
        let out2 = temp_dir("extract2");
        let info2 = extract_archive(&zip_small, &out2).unwrap();
        assert_eq!(info2.image_files, 0);
        assert!(!out2.join("clipboard_images").exists());

        let _ = fs::remove_dir_all(&data);
        let _ = fs::remove_dir_all(&out1);
        let _ = fs::remove_dir_all(&out2);
    }

    #[test]
    fn webdav_put_mkcol_and_get_roundtrip_against_local_server() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let stop_server = stop.clone();
        let server = thread::spawn(move || {
            // base64("user:pass")
            const EXPECTED_AUTH: &str = "dXNlcjpwYXNz";
            let mut stored: Vec<(String, Vec<u8>)> = Vec::new();
            let mut created_dirs: Vec<String> = Vec::new();
            listener.set_nonblocking(true).unwrap();
            while !stop_server.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        stream.set_nonblocking(false).unwrap();
                        let mut reader = BufReader::new(stream.try_clone().unwrap());
                        let mut request_line = String::new();
                        if reader.read_line(&mut request_line).unwrap_or(0) == 0 {
                            continue;
                        }
                        let mut parts = request_line.split_whitespace();
                        let method = parts.next().unwrap_or("").to_string();
                        let path = parts.next().unwrap_or("").to_string();
                        let mut content_length = 0usize;
                        let mut auth_ok = false;
                        loop {
                            let mut line = String::new();
                            if reader.read_line(&mut line).unwrap_or(0) == 0 {
                                break;
                            }
                            let trimmed = line.trim_end();
                            if trimmed.is_empty() {
                                break;
                            }
                            let lower = trimmed.to_ascii_lowercase();
                            if let Some(value) = lower.strip_prefix("content-length:") {
                                content_length = value.trim().parse().unwrap_or(0);
                            } else if lower.starts_with("authorization: basic ") {
                                auth_ok = trimmed.ends_with(EXPECTED_AUTH);
                            }
                        }
                        let mut body = vec![0u8; content_length];
                        if content_length > 0 {
                            reader.read_exact(&mut body).unwrap();
                        }
                        let (status, payload): (&str, Vec<u8>) = if !auth_ok {
                            ("401 Unauthorized", Vec::new())
                        } else {
                            match method.as_str() {
                                "MKCOL" => {
                                    let dir = path.trim_end_matches('/').to_string();
                                    if created_dirs.contains(&dir) {
                                        ("405 Method Not Allowed", Vec::new())
                                    } else {
                                        created_dirs.push(dir);
                                        ("201 Created", Vec::new())
                                    }
                                }
                                "PUT" => {
                                    if let Some(entry) = stored.iter_mut().find(|(p, _)| p == &path) {
                                        entry.1 = body;
                                    } else {
                                        stored.push((path.clone(), body));
                                    }
                                    ("201 Created", Vec::new())
                                }
                                "GET" => match stored.iter().find(|(p, _)| p == &path) {
                                    Some((_, bytes)) => ("200 OK", bytes.clone()),
                                    None => ("404 Not Found", Vec::new()),
                                },
                                "DELETE" => {
                                    let before = stored.len();
                                    stored.retain(|(p, _)| p != &path);
                                    if stored.len() < before {
                                        ("204 No Content", Vec::new())
                                    } else {
                                        ("404 Not Found", Vec::new())
                                    }
                                }
                                "PROPFIND" => {
                                    let mut xml = String::from("<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\">");
                                    for (p, bytes) in &stored {
                                        xml.push_str(&format!(
                                            "<D:response><D:href>{p}</D:href><D:propstat><D:prop><D:getcontentlength>{}</D:getcontentlength></D:prop></D:propstat></D:response>",
                                            bytes.len()
                                        ));
                                    }
                                    xml.push_str("</D:multistatus>");
                                    ("207 Multi-Status", xml.into_bytes())
                                }
                                _ => ("405 Method Not Allowed", Vec::new()),
                            }
                        };
                        let header = format!(
                            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            payload.len()
                        );
                        let _ = stream.write_all(header.as_bytes());
                        let _ = stream.write_all(&payload);
                        let _ = stream.flush();
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });

        let cfg = BackupConfig {
            provider: PROVIDER_WEBDAV.to_string(),
            url: format!("http://{addr}"),
            username: "user".to_string(),
            password: "pass".to_string(),
            remote_dir: "PinClip/nested".to_string(),
            include_images: false,
            ..Default::default()
        };
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            webdav_upload(&cfg, REMOTE_FILE_NAME, b"hello backup").await.unwrap();
            let got = webdav_download(&cfg, REMOTE_FILE_NAME).await.unwrap();
            assert_eq!(got, b"hello backup");

            let mut bad_auth = cfg.clone();
            bad_auth.password = "nope".to_string();
            assert!(webdav_upload(&bad_auth, REMOTE_FILE_NAME, b"x").await.is_err());

            assert!(webdav_download(&cfg, "absent.pcb").await.is_err());

            // Versioned files: upload, list (with sizes), delete (404 tolerated).
            let version_name = version_file_name(1_700_000_000);
            webdav_upload(&cfg, &version_name, b"versioned").await.unwrap();
            let entries = webdav_list(&cfg).await.unwrap();
            let listed = entries
                .iter()
                .find(|e| e.name == version_name)
                .expect("versioned file listed");
            assert_eq!(listed.size, Some(9));
            assert!(entries.iter().any(|e| e.name == REMOTE_FILE_NAME));
            assert_eq!(webdav_download(&cfg, &version_name).await.unwrap(), b"versioned");
            webdav_delete(&cfg, &version_name).await.unwrap();
            let after = webdav_list(&cfg).await.unwrap();
            assert!(!after.iter().any(|e| e.name == version_name));
            webdav_delete(&cfg, &version_name).await.unwrap();
        });

        stop.store(true, Ordering::Relaxed);
        let _ = server.join();
    }

    #[test]
    fn config_roundtrips_and_normalizes_defaults() {
        let dir = temp_dir("config");
        let manager = BackupManager::new(&dir).unwrap();
        let mut cfg = manager.get_config();
        assert_eq!(cfg.remote_dir, "PinClip");

        cfg.url = "  https://dav.example.com/root/  ".to_string();
        cfg.remote_dir = "  ".to_string();
        let saved = manager.save_config(cfg).unwrap();
        assert_eq!(saved.url, "https://dav.example.com/root/");
        assert_eq!(saved.remote_dir, "PinClip");

        let reloaded = BackupManager::new(&dir).unwrap();
        assert_eq!(reloaded.get_config().url, "https://dav.example.com/root/");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn provider_defaults_and_unknown_values_fall_back_to_webdav() {
        let legacy: BackupConfig = serde_json::from_str(
            r#"{"url":"https://dav.example.com/","remote_dir":"PinClip"}"#,
        )
        .unwrap();
        assert_eq!(legacy.provider, PROVIDER_WEBDAV);
        assert!(!legacy.is_icloud());

        let dir = temp_dir("provider");
        let manager = BackupManager::new(&dir).unwrap();
        let mut cfg = manager.get_config();
        cfg.provider = "  ICloud ".to_string();
        let saved = manager.save_config(cfg).unwrap();
        assert_eq!(saved.provider, PROVIDER_ICLOUD);
        let reloaded = BackupManager::new(&dir).unwrap().get_config();
        assert!(reloaded.is_icloud());

        // Unknown/future providers never fail loading or reset the rest of the config.
        fs::write(
            dir.join("backup_config.json"),
            r#"{"provider":"s3","url":"https://x.test"}"#,
        )
        .unwrap();
        let fallback = BackupManager::new(&dir).unwrap().get_config();
        assert_eq!(fallback.provider, PROVIDER_WEBDAV);
        assert_eq!(fallback.url, "https://x.test");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn icloud_config_skips_url_validation_while_webdav_requires_it() {
        let mut cfg = BackupConfig {
            provider: PROVIDER_ICLOUD.to_string(),
            ..Default::default()
        };
        assert!(cfg.validate().is_ok());
        cfg.provider = PROVIDER_WEBDAV.to_string();
        assert!(cfg.validate().is_err());
        cfg.url = "https://dav.example.com/".to_string();
        assert!(cfg.validate().is_ok());
    }

    #[test]
    fn icloud_upload_download_roundtrip_is_atomic_and_creates_folder() {
        let root = temp_dir("icloud_root");
        let target_dir = root.join("PinClip");
        assert!(!target_dir.exists());

        icloud_upload(&root, "PinClip", REMOTE_FILE_NAME, b"first backup").unwrap();
        assert_eq!(
            icloud_download(&root, "PinClip", REMOTE_FILE_NAME).unwrap(),
            b"first backup"
        );
        assert!(target_dir.join(REMOTE_FILE_NAME).is_file());

        // Overwriting replaces the file and leaves no temp files behind.
        icloud_upload(&root, "PinClip", REMOTE_FILE_NAME, b"second backup").unwrap();
        assert_eq!(
            icloud_download(&root, "PinClip", REMOTE_FILE_NAME).unwrap(),
            b"second backup"
        );
        let leftovers: Vec<String> = fs::read_dir(&target_dir)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().to_string())
            .filter(|n| n.contains(".tmp-"))
            .collect();
        assert!(leftovers.is_empty(), "leftover temp files: {leftovers:?}");

        // Path traversal attempts in remote_dir stay inside the cloud root.
        icloud_upload(&root, "../PinClipEscapeCheck", REMOTE_FILE_NAME, b"escape").unwrap();
        assert!(root.join("PinClipEscapeCheck").join(REMOTE_FILE_NAME).is_file());
        assert!(!root
            .parent()
            .unwrap()
            .join("PinClipEscapeCheck")
            .exists());

        // Empty / unsafe-only remote_dir falls back to the default folder.
        icloud_upload(&root, "../..", REMOTE_FILE_NAME, b"default").unwrap();
        assert_eq!(icloud_download(&root, "../..", REMOTE_FILE_NAME).unwrap(), b"default");

        // Missing file yields a clear error.
        let err = icloud_download(&root, "PinClip", "absent.pcb").unwrap_err();
        assert!(err.contains("No iCloud backup found"));

        let _ = fs::remove_dir_all(&root);
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn icloud_status_is_unavailable_off_macos() {
        let status = icloud_status("PinClip");
        assert!(!status.available);
        assert!(status.dir.is_empty());
        assert!(available_icloud_root().is_err());
    }

    #[test]
    fn version_names_are_utc_whitelisted_and_parse_roundtrip() {
        let name = version_file_name(1_700_000_000);
        assert_eq!(name, "pinclip-backup-20231114-221320.pcb");
        assert_eq!(parse_version_timestamp(&name), Some(1_700_000_000));
        assert!(is_valid_backup_name(&name));
        assert!(is_valid_backup_name(REMOTE_FILE_NAME));
        assert!(!is_valid_backup_name("pinclip-backup-x.pcb"));
        assert!(!is_valid_backup_name("../pinclip-backup-20231114-221320.pcb"));
        assert!(!is_valid_backup_name("pinclip-backup-20231314-221320.pcb"));
        assert!(!is_valid_backup_name("pinclip-backup-20231114-22132.pcb"));
        assert!(!is_valid_backup_name("pinclip-backup.pcb.bak"));
        assert_eq!(parse_version_timestamp(REMOTE_FILE_NAME), None);
    }

    #[test]
    fn pruning_keeps_newest_versions_and_never_the_latest_file() {
        let mut entries = vec![RemoteEntry {
            name: REMOTE_FILE_NAME.to_string(),
            size: None,
        }];
        for i in 1..=8i64 {
            entries.push(RemoteEntry {
                name: version_file_name(1_700_000_000 + i * 60),
                size: Some(1),
            });
        }
        let pruned = versions_to_prune(&entries, 5);
        assert_eq!(pruned.len(), 3);
        assert!(pruned.contains(&version_file_name(1_700_000_000 + 60)));
        assert!(pruned.contains(&version_file_name(1_700_000_000 + 120)));
        assert!(pruned.contains(&version_file_name(1_700_000_000 + 180)));
        assert!(!pruned.iter().any(|n| n == REMOTE_FILE_NAME));
        assert_eq!(versions_to_prune(&entries, 0).len(), 8);
        assert!(versions_to_prune(&entries, 10).is_empty());
    }

    #[test]
    fn data_fingerprint_tracks_rows_pins_history_settings_and_images() {
        use rusqlite::Connection;
        let dir = temp_dir("fingerprint");
        {
            let conn = Connection::open(dir.join("clipboard.db")).unwrap();
            conn.execute_batch(
                "CREATE TABLE clipboard_items (id INTEGER PRIMARY KEY, kind TEXT, content TEXT, pinned INTEGER DEFAULT 0, updated_at INTEGER, image_path TEXT);
                 CREATE TABLE translate_history (id INTEGER PRIMARY KEY AUTOINCREMENT, source_text TEXT NOT NULL, translated_text TEXT NOT NULL, source_lang TEXT, target_lang TEXT NOT NULL, provider_id TEXT NOT NULL, created_at INTEGER NOT NULL);",
            )
            .unwrap();
        }
        let base = data_fingerprint(&dir, false).unwrap();
        assert_eq!(base, data_fingerprint(&dir, false).unwrap());

        Connection::open(dir.join("clipboard.db")).unwrap().execute(
            "INSERT INTO clipboard_items (id, kind, content, pinned, updated_at, image_path) VALUES (1, 'text', 'hello', 0, 100, NULL)",
            [],
        )
        .unwrap();
        let with_row = data_fingerprint(&dir, false).unwrap();
        assert_ne!(base, with_row);

        // Pin toggles do not touch updated_at in the app; the fingerprint must still change.
        Connection::open(dir.join("clipboard.db")).unwrap().execute(
            "UPDATE clipboard_items SET pinned = 1 WHERE id = 1",
            [],
        )
        .unwrap();
        let with_pin = data_fingerprint(&dir, false).unwrap();
        assert_ne!(with_row, with_pin);

        Connection::open(dir.join("clipboard.db")).unwrap().execute(
            "INSERT INTO translate_history (source_text, translated_text, target_lang, provider_id, created_at) VALUES ('a', 'b', 'zh', 'p', 1)",
            [],
        )
        .unwrap();
        let with_history = data_fingerprint(&dir, false).unwrap();
        assert_ne!(with_pin, with_history);

        fs::write(dir.join("app_settings.json"), "{\"language\":\"zh\"}").unwrap();
        let with_settings = data_fingerprint(&dir, false).unwrap();
        assert_ne!(with_history, with_settings);
        assert_eq!(with_settings, data_fingerprint(&dir, false).unwrap());

        // Images only count when they are included in backups.
        fs::create_dir_all(dir.join("clipboard_images")).unwrap();
        fs::write(dir.join("clipboard_images/a.png"), [1u8, 2, 3]).unwrap();
        assert_eq!(with_settings, data_fingerprint(&dir, false).unwrap());
        assert_ne!(with_settings, data_fingerprint(&dir, true).unwrap());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn auto_decision_handles_skip_branches_and_due() {
        const INTERVAL_MS: i64 = 1440 * 60_000;
        let mut cfg = BackupConfig {
            provider: PROVIDER_WEBDAV.to_string(),
            url: "https://dav.example.com/".to_string(),
            auto_enabled: false,
            ..Default::default()
        };
        let state = BackupState::default();
        let now = 10 * INTERVAL_MS;
        assert_eq!(
            auto_decision(&cfg, &state, now, "fp1"),
            AutoDecision::Skip("disabled")
        );

        cfg.auto_enabled = true;
        assert_eq!(auto_decision(&cfg, &state, now, "fp1"), AutoDecision::Due);

        let recent = BackupState {
            last_success_at_ms: Some(now - 60_000),
            last_fingerprint: Some("fp1".to_string()),
            ..Default::default()
        };
        assert_eq!(
            auto_decision(&cfg, &recent, now, "fp2"),
            AutoDecision::Skip("not_due")
        );

        let same_data = BackupState {
            last_success_at_ms: Some(now - INTERVAL_MS - 1),
            last_fingerprint: Some("fp1".to_string()),
            ..Default::default()
        };
        assert_eq!(
            auto_decision(&cfg, &same_data, now, "fp1"),
            AutoDecision::Skip("unchanged")
        );
        assert_eq!(auto_decision(&cfg, &same_data, now, "fp2"), AutoDecision::Due);

        let failed = BackupState {
            last_error_at_ms: Some(now - 60_000),
            ..Default::default()
        };
        assert_eq!(
            auto_decision(&cfg, &failed, now, "fp1"),
            AutoDecision::Skip("cooldown")
        );
        let cooldown_over = BackupState {
            last_error_at_ms: Some(now - AUTO_BACKUP_RETRY_COOLDOWN_MS - 1),
            ..Default::default()
        };
        assert_eq!(
            auto_decision(&cfg, &cooldown_over, now, "fp1"),
            AutoDecision::Due
        );

        let mut bad_cfg = cfg.clone();
        bad_cfg.url = String::new();
        assert_eq!(
            auto_decision(&bad_cfg, &state, now, "fp1"),
            AutoDecision::Skip("config_invalid")
        );
    }

    #[test]
    fn icloud_list_delete_and_prune_cleanup() {
        let root = temp_dir("icloud_versions");
        fs::create_dir_all(root.join("PinClip")).unwrap();
        let v1 = version_file_name(1_700_000_000);
        let v2 = version_file_name(1_700_000_060);
        fs::write(root.join("PinClip").join(&v1), b"one").unwrap();
        fs::write(root.join("PinClip").join(&v2), b"two!").unwrap();
        fs::write(root.join("PinClip").join(REMOTE_FILE_NAME), b"latest").unwrap();
        fs::write(root.join("PinClip").join("junk.txt"), b"x").unwrap();

        let mut entries = icloud_list(&root, "PinClip").unwrap();
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        assert_eq!(entries.len(), 3);
        assert!(!entries.iter().any(|e| e.name == "junk.txt"));
        let listed_v2 = entries.iter().find(|e| e.name == v2).unwrap();
        assert_eq!(listed_v2.size, Some(4));
        assert_eq!(versions_to_prune(&entries, 1), vec![v1.clone()]);
        icloud_delete(&root, "PinClip", &v1).unwrap();
        assert!(!root.join("PinClip").join(&v1).exists());
        icloud_delete(&root, "PinClip", &v1).unwrap();
        assert!(icloud_delete(&root, "PinClip", "../junk.txt").is_err());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn backup_state_persists_and_config_values_are_clamped() {
        let dir = temp_dir("state");
        let manager = BackupManager::new(&dir).unwrap();
        let mut cfg = manager.get_config();
        cfg.auto_interval_minutes = 1;
        cfg.version_count = 999;
        let saved = manager.save_config(cfg).unwrap();
        assert_eq!(saved.auto_interval_minutes, MIN_AUTO_INTERVAL_MINUTES);
        assert_eq!(saved.version_count, MAX_VERSION_COUNT);
        manager.update_state(|s| {
            s.last_success_at_ms = Some(123);
            s.last_fingerprint = Some("abc".to_string());
        });
        let reloaded = BackupManager::new(&dir).unwrap();
        assert_eq!(reloaded.state().last_success_at_ms, Some(123));
        assert_eq!(reloaded.state().last_fingerprint.as_deref(), Some("abc"));
        let _ = fs::remove_dir_all(&dir);
    }
}
