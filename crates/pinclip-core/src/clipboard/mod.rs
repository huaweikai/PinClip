pub mod listener;
pub mod paste;
pub mod paste_stack;
pub mod store;

use std::borrow::Cow;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use arboard::{Clipboard, ImageData};
use serde::Serialize;

use crate::settings::ClipboardSettings;

pub use paste_stack::{PasteStackEntry, PasteStackOrder, PasteStackSnapshot, PasteStackState};
pub use store::{ClipItem, ClipKind, ClipQuery, ClipboardStore, SourceApp};
use store::hash_text;

#[derive(Debug, Clone, Serialize)]
pub struct PasteResult {
    pub pasted: bool,
    pub needs_permission: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct PasteStackPasteResult {
    pub popped: bool,
    pub pasted: bool,
    pub needs_permission: bool,
    pub snapshot: PasteStackSnapshot,
}

pub type ChangeCallback = Arc<dyn Fn() + Send + Sync>;

pub struct ClipboardManager {
    store: Mutex<ClipboardStore>,
    last_hash: Mutex<Option<String>>,
    suppress_until: Mutex<Option<Instant>>,
    ignore_concealed: AtomicBool,
    ignore_secrets: AtomicBool,
    ignored_apps: RwLock<Vec<String>>,
    paste_stack: Mutex<PasteStackState>,
    on_changed: RwLock<Option<ChangeCallback>>,
    on_stack_changed: RwLock<Option<ChangeCallback>>,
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
            paste_stack: Mutex::new(PasteStackState::default()),
            on_changed: RwLock::new(None),
            on_stack_changed: RwLock::new(None),
        }))
    }

    pub fn set_on_changed(&self, callback: Option<ChangeCallback>) {
        if let Ok(mut guard) = self.on_changed.write() {
            *guard = callback;
        }
    }

    pub fn set_on_stack_changed(&self, callback: Option<ChangeCallback>) {
        if let Ok(mut guard) = self.on_stack_changed.write() {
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

    pub fn notify_stack_changed(&self) {
        if let Ok(guard) = self.on_stack_changed.read() {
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
        let (id, hash) = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.upsert_text(text, source)?
        };
        self.set_last_hash(hash);
        let stack_changed = self
            .paste_stack
            .lock()
            .map(|mut st| st.push_recorded(PasteStackEntry::from_text(id, text)))
            .unwrap_or(false);
        if stack_changed {
            self.notify_stack_changed();
        }
        Ok(true)
    }

    pub fn record_image(
        &self,
        width: u32,
        height: u32,
        rgba: &[u8],
        source: Option<&SourceApp>,
    ) -> Result<bool, String> {
        let (id, hash) = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.upsert_image(width, height, rgba, source)?
        };
        self.set_last_hash(hash);
        let stack_changed = self
            .paste_stack
            .lock()
            .map(|mut st| st.push_recorded(PasteStackEntry::from_image(id, width, height)))
            .unwrap_or(false);
        if stack_changed {
            self.notify_stack_changed();
        }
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
        let cleared_stack = self
            .paste_stack
            .lock()
            .map(|mut st| {
                let had = st.snapshot().count > 0;
                st.clear_entries();
                had
            })
            .unwrap_or(false);
        if cleared_stack {
            self.notify_stack_changed();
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
        write_clip_item_to_clipboard(&item)?;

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

    // MARK: - Paste Stack (Sequential Paste Queue)

    pub fn paste_stack_state(&self) -> Result<PasteStackSnapshot, String> {
        let st = self
            .paste_stack
            .lock()
            .map_err(|_| "Paste stack lock poisoned")?;
        Ok(st.snapshot())
    }

    pub fn paste_stack_start(&self) -> Result<PasteStackSnapshot, String> {
        let snap = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            st.start()
        };
        self.notify_stack_changed();
        Ok(snap)
    }

    pub fn paste_stack_stop(&self) -> Result<PasteStackSnapshot, String> {
        let snap = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            st.stop()
        };
        self.notify_stack_changed();
        Ok(snap)
    }

    pub fn paste_stack_set_recording(&self, recording: bool) -> Result<PasteStackSnapshot, String> {
        let snap = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            st.set_recording(recording)
        };
        self.notify_stack_changed();
        Ok(snap)
    }

    pub fn paste_stack_set_order(&self, order: PasteStackOrder) -> Result<PasteStackSnapshot, String> {
        let snap = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            st.set_order(order)
        };
        self.notify_stack_changed();
        Ok(snap)
    }

    pub fn paste_stack_enqueue_item(&self, id: i64) -> Result<PasteStackSnapshot, String> {
        let (item, _) = {
            let store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store
                .get_by_id(id)?
                .ok_or_else(|| format!("Clipboard item {id} not found"))?
        };
        let entry = PasteStackEntry::from_clip_item(&item);
        let snap = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            st.enqueue_manual(entry)
        };
        self.notify_stack_changed();
        Ok(snap)
    }

    pub fn paste_stack_skip(&self) -> Result<PasteStackSnapshot, String> {
        let (popped, snap) = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            let popped = st.pop_next().is_some();
            (popped, st.snapshot())
        };
        if popped {
            self.notify_stack_changed();
        }
        Ok(snap)
    }

    pub fn paste_stack_clear(&self) -> Result<PasteStackSnapshot, String> {
        let snap = {
            let mut st = self
                .paste_stack
                .lock()
                .map_err(|_| "Paste stack lock poisoned")?;
            st.clear_entries()
        };
        self.notify_stack_changed();
        Ok(snap)
    }

    /// Pops the next valid item from the Paste Stack, writes it to the OS clipboard without
    /// re-enqueuing it, and optionally fires an in-place paste into the currently focused app.
    pub fn paste_stack_paste_next(&self, auto_paste: bool) -> Result<PasteStackPasteResult, String> {
        let mut resolved: Option<(PasteStackEntry, ClipItem, String)> = None;
        let mut mutated = false;

        loop {
            let next = {
                let mut st = self
                    .paste_stack
                    .lock()
                    .map_err(|_| "Paste stack lock poisoned")?;
                st.pop_next()
            };
            let Some(entry) = next else {
                break;
            };
            mutated = true;
            let found = {
                let store = self
                    .store
                    .lock()
                    .map_err(|_| "Clipboard store lock poisoned")?;
                store.get_by_id(entry.item_id)?
            };
            if let Some((item, hash)) = found {
                resolved = Some((entry, item, hash));
                break;
            }
        }

        let Some((entry, item, hash)) = resolved else {
            let snapshot = self.paste_stack_state()?;
            if mutated {
                self.notify_stack_changed();
            }
            return Ok(PasteStackPasteResult {
                popped: false,
                pasted: false,
                needs_permission: false,
                snapshot,
            });
        };

        // Text self-copies are deduplicated accurately by `last_hash`; images need a brief
        // capture suppression window in case OS PNG/color-space roundtrip alters raw RGBA bytes.
        if item.kind == ClipKind::Image {
            self.suppress_capture_for(Duration::from_millis(500));
        }
        self.set_last_hash(hash);
        if let Err(err) = write_clip_item_to_clipboard(&item) {
            if let Ok(mut st) = self.paste_stack.lock() {
                st.restore_popped(entry);
            }
            if mutated {
                self.notify_stack_changed();
            }
            return Err(err);
        }

        {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            let _ = store.touch_item(item.id);
        }

        let snapshot = self.paste_stack_state()?;
        self.notify_changed();
        self.notify_stack_changed();

        let (pasted, needs_permission) = if auto_paste {
            if paste::trigger_paste_in_place_async() {
                (true, false)
            } else {
                (false, true)
            }
        } else {
            (false, false)
        };

        Ok(PasteStackPasteResult {
            popped: true,
            pasted,
            needs_permission,
            snapshot,
        })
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
        let stack_changed = self
            .paste_stack
            .lock()
            .map(|mut st| st.remove_item_id(id))
            .unwrap_or(false);
        if stack_changed {
            self.notify_stack_changed();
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
        let stack_changed = {
            let store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            self.paste_stack
                .lock()
                .map(|mut st| st.retain_ids(|id| store.get_by_id(id).ok().flatten().is_some()))
                .unwrap_or(false)
        };
        if stack_changed {
            self.notify_stack_changed();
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

fn write_clip_item_to_clipboard(item: &ClipItem) -> Result<(), String> {
    match item.kind {
        ClipKind::Text => write_text_to_clipboard(&item.content),
        ClipKind::Image => {
            let path = item
                .image_path
                .as_deref()
                .ok_or_else(|| "Missing image path for clipboard item".to_string())?;
            let dyn_img = image::open(path)
                .map_err(|e| format!("Failed to load image from disk: {e}"))?;
            let rgba = dyn_img.to_rgba8();
            let (w, h) = rgba.dimensions();
            let raw_bytes = rgba.into_raw();
            let mut last_err = String::new();
            for attempt in 0..5 {
                match Clipboard::new().and_then(|mut cb| {
                    cb.set_image(ImageData {
                        width: w as usize,
                        height: h as usize,
                        bytes: Cow::Borrowed(&raw_bytes),
                    })
                }) {
                    Ok(()) => return Ok(()),
                    Err(e) => last_err = format!("Failed to write image to clipboard: {e}"),
                }
                if attempt < 4 {
                    std::thread::sleep(Duration::from_millis(25 * (attempt as u64 + 1)));
                }
            }
            Err(last_err)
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
