pub mod listener;
pub mod paste;
pub mod store;

use std::borrow::Cow;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use arboard::{Clipboard, ImageData};
use serde::Serialize;

use crate::settings::ClipboardSettings;

pub use store::{ClipItem, ClipKind, ClipQuery, ClipboardStore, SourceApp};
use store::hash_text;

#[derive(Debug, Clone, Serialize)]
pub struct PasteResult {
    pub pasted: bool,
    pub needs_permission: bool,
}

pub type ChangeCallback = Arc<dyn Fn() + Send + Sync>;

pub struct ClipboardManager {
    store: Mutex<ClipboardStore>,
    last_hash: Mutex<Option<String>>,
    suppress_until: Mutex<Option<Instant>>,
    ignore_concealed: AtomicBool,
    ignore_secrets: AtomicBool,
    ignored_apps: RwLock<Vec<String>>,
    on_changed: RwLock<Option<ChangeCallback>>,
}

impl ClipboardManager {
    pub fn new(data_dir: &Path, settings: &ClipboardSettings) -> Result<Arc<Self>, String> {
        let mut store = ClipboardStore::open(data_dir)?;
        let _ = store.set_retention(settings.max_items, settings.retention_days);
        let initial_hash = store.latest_hash().unwrap_or(None);
        let normalized_ignored = normalize_ignored_rules(&settings.ignored_apps);
        Ok(Arc::new(Self {
            store: Mutex::new(store),
            last_hash: Mutex::new(initial_hash),
            suppress_until: Mutex::new(None),
            ignore_concealed: AtomicBool::new(settings.ignore_concealed),
            ignore_secrets: AtomicBool::new(settings.ignore_secrets),
            ignored_apps: RwLock::new(normalized_ignored),
            on_changed: RwLock::new(None),
        }))
    }

    pub fn set_on_changed(&self, callback: Option<ChangeCallback>) {
        if let Ok(mut guard) = self.on_changed.write() {
            *guard = callback;
        }
    }

    pub fn notify_changed(&self) {
        if let Ok(guard) = self.on_changed.read() {
            if let Some(cb) = guard.as_ref() {
                cb();
            }
        }
    }

    pub fn ignore_concealed(&self) -> bool {
        self.ignore_concealed.load(Ordering::Relaxed)
    }

    pub fn ignore_secrets(&self) -> bool {
        self.ignore_secrets.load(Ordering::Relaxed)
    }

    pub fn is_source_app_ignored(&self, source: Option<&SourceApp>) -> bool {
        let Some(src) = source else {
            return false;
        };
        let Ok(rules) = self.ignored_apps.read() else {
            return false;
        };
        if rules.is_empty() {
            return false;
        }
        matches_ignored_app(src, &rules)
    }

    pub fn should_ignore_text(&self, text: &str) -> bool {
        self.ignore_secrets() && crate::dev_tools::contains_secret_material(text)
    }

    pub fn list_known_apps(&self) -> Result<Vec<SourceApp>, String> {
        let store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        store.list_known_apps(40)
    }

    pub fn apply_settings(&self, settings: &ClipboardSettings) -> Result<usize, String> {
        self.ignore_concealed
            .store(settings.ignore_concealed, Ordering::Relaxed);
        self.ignore_secrets
            .store(settings.ignore_secrets, Ordering::Relaxed);
        if let Ok(mut guard) = self.ignored_apps.write() {
            *guard = normalize_ignored_rules(&settings.ignored_apps);
        }
        let deleted = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.set_retention(settings.max_items, settings.retention_days)?
        };
        if deleted > 0 {
            self.notify_changed();
        }
        Ok(deleted)
    }

    pub fn suppress_capture_for(&self, duration: Duration) {
        if let Ok(mut guard) = self.suppress_until.lock() {
            *guard = Some(Instant::now() + duration);
        }
    }

    pub fn is_capture_suppressed(&self) -> bool {
        if let Ok(guard) = self.suppress_until.lock() {
            if let Some(until) = *guard {
                return Instant::now() < until;
            }
        }
        false
    }

    pub fn is_last_hash(&self, hash: &str) -> bool {
        self.last_hash
            .lock()
            .map(|guard| guard.as_deref() == Some(hash))
            .unwrap_or(false)
    }

    fn set_last_hash(&self, hash: String) {
        if let Ok(mut guard) = self.last_hash.lock() {
            *guard = Some(hash);
        }
    }

    pub fn record_text(&self, text: &str, source: Option<&SourceApp>) -> Result<bool, String> {
        let mut store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        let (_id, hash) = store.upsert_text(text, source)?;
        self.set_last_hash(hash);
        Ok(true)
    }

    pub fn record_image(
        &self,
        width: u32,
        height: u32,
        rgba: &[u8],
        source: Option<&SourceApp>,
    ) -> Result<bool, String> {
        let mut store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        let (_id, hash) = store.upsert_image(width, height, rgba, source)?;
        self.set_last_hash(hash);
        Ok(true)
    }

    /// Writes a consistent snapshot of the clipboard database for backups.
    pub fn snapshot_database_to(&self, dest: &Path) -> Result<(), String> {
        let store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        store.vacuum_into(dest)
    }

    /// Replaces clipboard items (and translation history) with a restored database snapshot.
    /// When `images_source` is provided, `clipboard_images/` is replaced with its files.
    pub fn restore_database_from(
        &self,
        source_db: &Path,
        images_source: Option<&Path>,
    ) -> Result<usize, String> {
        let mut store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        let image_count = match images_source {
            Some(dir) => store.replace_images_from(dir)?,
            None => 0,
        };
        store.import_from_database(source_db)?;
        let latest = store.latest_hash()?;
        drop(store);
        if let Ok(mut guard) = self.last_hash.lock() {
            *guard = latest;
        }
        self.notify_changed();
        Ok(image_count)
    }

    pub fn list(&self, query: &ClipQuery) -> Result<Vec<ClipItem>, String> {
        let store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        store.list(query)
    }

    pub fn get_item_content(&self, id: i64) -> Result<String, String> {
        let store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        store
            .get_content_by_id(id)?
            .ok_or_else(|| format!("Clipboard item {id} not found"))
    }

    /// Writes the selected clipboard item to the OS clipboard and optionally triggers
    /// synthetic paste into the previously focused application.
    /// Native callers should hide their clipboard window immediately before (or right after) calling.
    pub fn copy_item(&self, id: i64, auto_paste: bool) -> Result<PasteResult, String> {
        let (item, hash) = {
            let store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store
                .get_by_id(id)?
                .ok_or_else(|| format!("Clipboard item {id} not found"))?
        };

        self.set_last_hash(hash);

        match item.kind {
            ClipKind::Text => write_text_to_clipboard(&item.content)?,
            ClipKind::Image => {
                let path = item
                    .image_path
                    .ok_or_else(|| "Missing image path for clipboard item".to_string())?;
                let dyn_img = image::open(&path)
                    .map_err(|e| format!("Failed to load image from disk: {e}"))?;
                let rgba = dyn_img.to_rgba8();
                let (w, h) = rgba.dimensions();
                let raw_bytes = rgba.into_raw();
                let mut last_err = String::new();
                let mut ok = false;
                for attempt in 0..5 {
                    match Clipboard::new().and_then(|mut cb| {
                        cb.set_image(ImageData {
                            width: w as usize,
                            height: h as usize,
                            bytes: Cow::Borrowed(&raw_bytes),
                        })
                    }) {
                        Ok(()) => {
                            ok = true;
                            break;
                        }
                        Err(e) => last_err = format!("Failed to write image to clipboard: {e}"),
                    }
                    if attempt < 4 {
                        std::thread::sleep(Duration::from_millis(25 * (attempt as u64 + 1)));
                    }
                }
                if !ok {
                    return Err(last_err);
                }
            }
        }

        {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.touch_item(id)?;
        }

        self.notify_changed();

        Ok(complete_paste(auto_paste))
    }

    /// Writes arbitrary (user-edited) text to the OS clipboard and optionally pastes it
    /// into the previously focused application. Unlike `copy_item`, this does not create
    /// or touch a clipboard history entry.
    pub fn copy_text(&self, text: &str, auto_paste: bool) -> Result<PasteResult, String> {
        if text.is_empty() {
            return Err("Cannot copy empty text".to_string());
        }
        write_text_to_clipboard(text)?;
        self.set_last_hash(hash_text(text));
        Ok(complete_paste(auto_paste))
    }

    pub fn toggle_pin(&self, id: i64) -> Result<bool, String> {
        let pinned = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.toggle_pin(id)?
        };
        self.notify_changed();
        Ok(pinned)
    }

    pub fn delete(&self, id: i64) -> Result<(), String> {
        {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.delete(id)?;
        }
        if let Ok(mut guard) = self.last_hash.lock() {
            *guard = None;
        }
        self.notify_changed();
        Ok(())
    }

    pub fn clear_unpinned(&self) -> Result<(), String> {
        {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.clear_unpinned()?;
        }
        if let Ok(mut guard) = self.last_hash.lock() {
            *guard = None;
        }
        self.notify_changed();
        Ok(())
    }

    pub fn shrink_memory(&self) {
        if let Ok(store) = self.store.lock() {
            store.shrink_memory();
        }
    }
}

fn write_text_to_clipboard(text: &str) -> Result<(), String> {
    let mut last_err = String::new();
    for attempt in 0..5 {
        match Clipboard::new().and_then(|mut cb| cb.set_text(text.to_string())) {
            Ok(()) => return Ok(()),
            Err(e) => last_err = format!("Failed to write text to clipboard: {e}"),
        }
        if attempt < 4 {
            std::thread::sleep(Duration::from_millis(25 * (attempt as u64 + 1)));
        }
    }
    Err(last_err)
}

fn normalize_ignored_rules(apps: &[String]) -> Vec<String> {
    apps.iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect()
}

fn matches_ignored_app(source: &SourceApp, rules_lower: &[String]) -> bool {
    let id_lower = source.id.trim().to_ascii_lowercase();
    let name_lower = source.name.trim().to_ascii_lowercase();
    // Extract Windows/Unix executable file name and stem (e.g. `mstsc.exe` / `mstsc`)
    let file_name_lower = id_lower
        .rsplit(['\\', '/'])
        .next()
        .filter(|s| !s.is_empty() && *s != id_lower.as_str());
    let file_stem_lower = file_name_lower.and_then(|f| f.strip_suffix(".exe"));

    rules_lower.iter().any(|rule| {
        (!id_lower.is_empty() && rule == &id_lower)
            || (!name_lower.is_empty() && rule == &name_lower)
            || file_name_lower.is_some_and(|f| rule == f)
            || file_stem_lower.is_some_and(|s| rule == s)
    })
}

fn complete_paste(auto_paste: bool) -> PasteResult {
    if auto_paste {
        if paste::trigger_paste_async() {
            return PasteResult {
                pasted: true,
                needs_permission: false,
            };
        }
        paste::restore_previous_app();
        return PasteResult {
            pasted: false,
            needs_permission: true,
        };
    }
    PasteResult {
        pasted: false,
        needs_permission: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_ignored_apps_across_macos_and_windows_identities() {
        let rules = normalize_ignored_rules(&[
            "com.apple.Terminal".to_string(),
            "WeChat".to_string(),
            "mstsc.exe".to_string(),
            "WindowsTerminal".to_string(),
        ]);

        let mac_term = SourceApp {
            id: "com.apple.Terminal".to_string(),
            name: "Terminal".to_string(),
        };
        assert!(matches_ignored_app(&mac_term, &rules));

        let mac_wechat = SourceApp {
            id: "com.tencent.xinWeChat".to_string(),
            name: "WeChat".to_string(),
        };
        assert!(matches_ignored_app(&mac_wechat, &rules));

        let win_rdp = SourceApp {
            id: r"C:\Windows\System32\mstsc.exe".to_string(),
            name: "mstsc".to_string(),
        };
        assert!(matches_ignored_app(&win_rdp, &rules));

        let win_term = SourceApp {
            id: r"C:\Program Files\WindowsApps\WindowsTerminal.exe".to_string(),
            name: "WindowsTerminal".to_string(),
        };
        assert!(matches_ignored_app(&win_term, &rules));

        // Partial substring must NOT match unrelated apps
        let safari = SourceApp {
            id: "com.apple.Safari".to_string(),
            name: "Safari".to_string(),
        };
        assert!(!matches_ignored_app(&safari, &rules));
    }
}
