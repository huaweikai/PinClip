pub mod listener;
mod ocr_index;
pub mod paste;
pub mod paste_stack;
pub mod snippet;
pub mod store;

use std::borrow::Cow;
use std::collections::VecDeque;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
#[cfg(target_os = "macos")]
use std::sync::atomic::AtomicI64;
use std::sync::{Arc, Condvar, Mutex, RwLock};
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

#[derive(Debug, Clone)]
struct OcrIndexJob {
    id: i64,
    image_path: String,
    is_backfill: bool,
}

type OcrIndexQueue = Arc<(Mutex<VecDeque<OcrIndexJob>>, Condvar)>;

/// Pacing for background clipboard image OCR so startup backfill and rapid screenshot bursts
/// trickle gently in the background without spiking CPU or RAM.
const OCR_BACKFILL_INITIAL_DELAY: Duration = Duration::from_secs(3);
const OCR_BACKFILL_INTERVAL: Duration = Duration::from_secs(4);
const OCR_LIVE_INTERVAL: Duration = Duration::from_secs(1);

pub struct ClipboardManager {
    store: Mutex<ClipboardStore>,
    last_hash: Mutex<Option<String>>,
    suppress_until: Mutex<Option<Instant>>,
    ignore_concealed: AtomicBool,
    ignore_secrets: AtomicBool,
    index_image_ocr: AtomicBool,
    ignored_apps: RwLock<Vec<String>>,
    #[cfg(target_os = "macos")]
    ignored_pasteboard_change: AtomicI64,
    ocr_queue: OcrIndexQueue,
    ocr_worker_running: AtomicBool,
    ocr_stop: Arc<AtomicBool>,
    ocr_generation: AtomicU64,
    paste_stack: Mutex<PasteStackState>,
    paste_stack_dispatch: Mutex<()>,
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
            index_image_ocr: AtomicBool::new(settings.index_image_ocr),
            ignored_apps: RwLock::new(normalized_ignored),
            #[cfg(target_os = "macos")]
            ignored_pasteboard_change: AtomicI64::new(-1),
            ocr_queue: Arc::new((Mutex::new(VecDeque::new()), Condvar::new())),
            ocr_worker_running: AtomicBool::new(false),
            ocr_stop: Arc::new(AtomicBool::new(false)),
            ocr_generation: AtomicU64::new(0),
            paste_stack: Mutex::new(PasteStackState::default()),
            paste_stack_dispatch: Mutex::new(()),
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

    #[cfg(target_os = "macos")]
    pub fn note_app_deactivation(&self, source: &SourceApp, change_count: i64) {
        if self.is_source_app_ignored(Some(source)) {
            self.ignored_pasteboard_change.fetch_max(change_count, Ordering::SeqCst);
        }
    }

    #[cfg(target_os = "macos")]
    fn is_ignored_pasteboard_change(&self, change_count: Option<i64>) -> bool {
        change_count.is_some_and(|count| self.ignored_pasteboard_change.load(Ordering::SeqCst) == count)
    }

    pub fn list_known_apps(&self) -> Result<Vec<SourceApp>, String> {
        let store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        store.list_known_apps(40)
    }

    pub fn index_image_ocr(&self) -> bool {
        self.index_image_ocr.load(Ordering::Relaxed)
    }

    /// Starts the low-priority background image OCR indexing worker if enabled,
    /// and queues up to 25 recent unindexed screenshots for backfill.
    pub fn ensure_ocr_indexer(self: &Arc<Self>) {
        if !self.index_image_ocr() {
            return;
        }
        {
            let Ok(_queue) = self.ocr_queue.0.lock() else { return };
            self.ocr_stop.store(false, Ordering::SeqCst);
            if !self.ocr_worker_running.swap(true, Ordering::SeqCst) {
                let weak_mgr = Arc::downgrade(self);
                let queue_pair = self.ocr_queue.clone();
                let stop_flag = self.ocr_stop.clone();
                if std::thread::Builder::new()
                    .name("pinclip-clip-ocr-indexer".to_string())
                    .spawn(move || ocr_indexer_loop(weak_mgr, queue_pair, stop_flag))
                    .is_err()
                {
                    self.ocr_worker_running.store(false, Ordering::SeqCst);
                    return;
                }
            }
        }

        // Backfill recent unindexed images slowly in the background (newest first, capped at 25)
        let pending = self
            .store
            .lock()
            .ok()
            .and_then(|store| store.list_unindexed_images(25).ok())
            .unwrap_or_default();
        for (id, path) in pending {
            self.enqueue_ocr_job(id, path, true);
        }
    }

    pub fn stop_ocr_indexer(&self) {
        if let Ok(_store) = self.store.lock() {
            self.invalidate_ocr_jobs(true);
        }
    }

    // Call under the store lock so a running scan cannot write after this invalidation.
    fn invalidate_ocr_jobs(&self, stop: bool) {
        if let Ok(mut queue) = self.ocr_queue.0.lock() {
            self.ocr_generation.fetch_add(1, Ordering::SeqCst);
            queue.clear();
            if stop {
                self.ocr_stop.store(true, Ordering::SeqCst);
                self.ocr_queue.1.notify_all();
            }
        }
    }

    fn enqueue_ocr_job(&self, id: i64, image_path: String, is_backfill: bool) {
        if !self.index_image_ocr() || self.ocr_stop.load(Ordering::Relaxed) {
            return;
        }
        let (lock, cv) = &*self.ocr_queue;
        if let Ok(mut q) = lock.lock() {
            if !self.index_image_ocr() || self.ocr_stop.load(Ordering::SeqCst) {
                return;
            }
            if !q.iter().any(|existing| existing.id == id) {
                if q.len() >= 64 {
                    q.pop_back();
                }
                let job = OcrIndexJob {
                    id,
                    image_path,
                    is_backfill,
                };
                if is_backfill {
                    q.push_back(job);
                } else {
                    // Prioritize freshly copied images ahead of historical backfill items.
                    let insert_pos = q
                        .iter()
                        .position(|existing| existing.is_backfill)
                        .unwrap_or(q.len());
                    q.insert(insert_pos, job);
                }
                cv.notify_one();
            }
        }
    }

    pub fn apply_settings(self: &Arc<Self>, settings: &ClipboardSettings) -> Result<usize, String> {
        self.update_settings(settings, true)
    }

    pub(crate) fn apply_restored_settings(
        self: &Arc<Self>,
        settings: &ClipboardSettings,
        restored_history: bool,
    ) -> Result<usize, String> {
        self.update_settings(settings, !restored_history)
    }

    fn update_settings(
        self: &Arc<Self>,
        settings: &ClipboardSettings,
        prune: bool,
    ) -> Result<usize, String> {
        self.ignore_concealed
            .store(settings.ignore_concealed, Ordering::Relaxed);
        self.ignore_secrets
            .store(settings.ignore_secrets, Ordering::Relaxed);
        if let Ok(mut guard) = self.ignored_apps.write() {
            *guard = normalize_ignored_rules(&settings.ignored_apps);
        }
        let (deleted, start_indexer) = {
            let mut store = self.store.lock().map_err(|_| "Clipboard store lock poisoned")?;
            let deleted = if prune {
                store.set_retention(settings.max_items, settings.retention_days)?
            } else {
                store.configure_retention(settings.max_items, settings.retention_days);
                0
            };
            let prev_ocr = self.index_image_ocr.swap(settings.index_image_ocr, Ordering::SeqCst);
            if prev_ocr && !settings.index_image_ocr {
                self.invalidate_ocr_jobs(true);
            }
            (deleted, settings.index_image_ocr && !prev_ocr)
        };
        if start_indexer {
            self.ensure_ocr_indexer();
        }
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
        let (id, hash, unindexed_path) = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            let (id, hash) = store.upsert_image(width, height, rgba, source)?;
            let unindexed = if self.index_image_ocr() {
                store.get_unindexed_image(id).ok().flatten().map(|(_, p)| p)
            } else {
                None
            };
            (id, hash, unindexed)
        };
        self.set_last_hash(hash);
        if let Some(path) = unindexed_path {
            self.enqueue_ocr_job(id, path, false);
        }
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

    pub fn record_files(&self, paths: &[String], source: Option<&SourceApp>) -> Result<bool, String> {
        let (id, hash) = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.upsert_files(paths, source)?
        };
        self.set_last_hash(hash);
        let stack_changed = self
            .paste_stack
            .lock()
            .map(|mut st| st.push_recorded(PasteStackEntry::from_files(id, paths)))
            .unwrap_or(false);
        if stack_changed {
            self.notify_stack_changed();
        }
        Ok(true)
    }

    pub fn update_snippet(
        &self,
        id: i64,
        note: Option<&str>,
        content: Option<&str>,
    ) -> Result<ClipItem, String> {
        let updated = {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.update_snippet(id, note, content)?
        };
        self.notify_changed();
        Ok(updated)
    }

    /// Copies shell-escaped file path(s) of a `ClipKind::File` item to the OS clipboard.
    pub fn copy_file_paths(&self, id: i64, auto_paste: bool) -> Result<PasteResult, String> {
        let (item, _) = {
            let store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store
                .get_by_id(id)?
                .ok_or_else(|| format!("Clipboard item {id} not found"))?
        };
        let paths = item
            .file_paths
            .unwrap_or_else(|| store::parse_file_paths(&item.content));
        if paths.is_empty() {
            return Err("No file paths found for item".to_string());
        }
        let escaped = snippet::format_escaped_file_paths(&paths);
        self.copy_text(&escaped, auto_paste)
    }

    /// Writes a consistent snapshot of the clipboard database for backups.
    pub fn snapshot_database_to(&self, dest: &Path) -> Result<(), String> {
        let store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        store.vacuum_into(dest)
    }

    pub(crate) fn snapshot_for_restore(&self, dir: &Path) -> Result<(), String> {
        self.store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?
            .snapshot_for_restore(dir)
    }

    /// Replaces clipboard items (and translation history) with a restored database snapshot.
    /// When `images_source` is provided, `clipboard_images/` is replaced with its files.
    pub fn restore_database_from(
        self: &Arc<Self>,
        source_db: &Path,
        images_source: Option<&Path>,
    ) -> Result<usize, String> {
        let mut store = self
            .store
            .lock()
            .map_err(|_| "Clipboard store lock poisoned")?;
        let image_count = match images_source {
            Some(dir) => store.restore_with_images(source_db, dir)?,
            None => {
                store.import_from_database(source_db)?;
                0
            }
        };
        self.invalidate_ocr_jobs(false);
        let latest = store.latest_hash().unwrap_or_default();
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
        if !self.ocr_stop.load(Ordering::SeqCst) {
            self.ensure_ocr_indexer();
        }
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
        #[cfg(target_os = "macos")]
        let target_pid = paste::previous_app_pid();
        let (item, hash) = {
            let store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store
                .get_by_id(id)?
                .ok_or_else(|| format!("Clipboard item {id} not found"))?
        };

        #[cfg(target_os = "macos")]
        if auto_paste && item.kind == ClipKind::File {
            let change_count = write_files_to_clipboard(&file_paths(&item))?;
            self.record_item_copy(id, hash)?;
            return Ok(paste::paste_macos_files(target_pid, change_count));
        }

        let written_hash = write_clip_item_to_clipboard(&item, &hash)?;
        self.record_item_copy(id, written_hash)?;
        Ok(complete_paste(auto_paste))
    }

    fn record_item_copy(&self, id: i64, hash: String) -> Result<(), String> {
        self.set_last_hash(hash);
        {
            let mut store = self
                .store
                .lock()
                .map_err(|_| "Clipboard store lock poisoned")?;
            store.touch_item(id)?;
        }

        self.notify_changed();
        Ok(())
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
        let _dispatch = self
            .paste_stack_dispatch
            .lock()
            .map_err(|_| "Paste stack dispatch lock poisoned")?;
        if auto_paste {
            if !paste::check_accessibility(false) {
                return Ok(PasteStackPasteResult {
                    popped: false,
                    pasted: false,
                    needs_permission: true,
                    snapshot: self.paste_stack_state()?,
                });
            }
            paste::prepare_paste_in_place();
        }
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
        match write_clip_item_to_clipboard(&item, &hash) {
            Ok(written_hash) => self.set_last_hash(written_hash),
            Err(err) => {
                if let Ok(mut st) = self.paste_stack.lock() {
                    st.restore_popped(entry);
                }
                if mutated {
                    self.notify_stack_changed();
                }
                return Err(err);
            }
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

        if auto_paste {
            paste::paste_in_place();
        }

        Ok(PasteStackPasteResult {
            popped: true,
            pasted: auto_paste,
            needs_permission: false,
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
        let resolved = snippet::expand_placeholders(text);
        write_text_to_clipboard(&resolved)?;
        self.set_last_hash(hash_text(&resolved));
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

#[cfg(target_os = "macos")]
fn with_ocr_autoreleasepool<R>(f: impl FnOnce() -> R) -> R {
    objc2::rc::autoreleasepool(|_| f())
}

#[cfg(not(target_os = "macos"))]
fn with_ocr_autoreleasepool<R>(f: impl FnOnce() -> R) -> R {
    f()
}

fn wait_interruptible(
    lock: &Mutex<VecDeque<OcrIndexJob>>,
    cv: &Condvar,
    stop_flag: &AtomicBool,
    duration: Duration,
    wake_on_live_job: bool,
) -> bool {
    let deadline = Instant::now() + duration;
    let Ok(mut q) = lock.lock() else {
        return false;
    };
    while !stop_flag.load(Ordering::SeqCst) {
        if wake_on_live_job && q.front().is_some_and(|job| !job.is_backfill) {
            return true;
        }
        let now = Instant::now();
        if now >= deadline {
            return true;
        }
        let Ok((next, _)) = cv.wait_timeout(q, deadline - now) else {
            return false;
        };
        q = next;
    }
    false
}

fn ocr_indexer_loop(
    weak_mgr: std::sync::Weak<ClipboardManager>,
    queue_pair: OcrIndexQueue,
    stop_flag: Arc<AtomicBool>,
) {
    let (lock, cv) = &*queue_pair;
    let mut backfill_settled = false;
    loop {
        let job = {
            let Ok(mut q) = lock.lock() else {
                break;
            };
            while q.is_empty() && !stop_flag.load(Ordering::Relaxed) {
                backfill_settled = false;
                let Ok(next) = cv.wait(q) else {
                    return;
                };
                q = next;
            }
            let Some(mgr) = weak_mgr.upgrade() else {
                return;
            };
            if stop_flag.load(Ordering::SeqCst) {
                mgr.ocr_worker_running.store(false, Ordering::SeqCst);
                return;
            }
            let should_delay_backfill =
                !backfill_settled && q.front().is_some_and(|job| job.is_backfill);
            if should_delay_backfill {
                drop(q);
                backfill_settled = true;
                if !wait_interruptible(lock, cv, &stop_flag, OCR_BACKFILL_INITIAL_DELAY, true) {
                    if let Some(mgr) = weak_mgr.upgrade() {
                        mgr.ocr_worker_running.store(false, Ordering::SeqCst);
                    }
                    return;
                }
                continue;
            }
            q.pop_front()
                .map(|job| (job, mgr.ocr_generation.load(Ordering::SeqCst)))
        };

        let Some((job, generation)) = job else {
            continue;
        };
        let Some(mgr) = weak_mgr.upgrade() else {
            return;
        };
        let is_current = || {
            mgr.index_image_ocr()
                && !stop_flag.load(Ordering::SeqCst)
                && mgr.ocr_generation.load(Ordering::SeqCst) == generation
        };
        if !is_current() {
            continue;
        }

        let result = with_ocr_autoreleasepool(|| {
            ocr_index::recognize(Path::new(&job.image_path), is_current)
        });
        if let Ok(blocks) = result {
            let extracted = blocks
                .into_iter()
                .map(|block| block.text)
                .collect::<Vec<_>>()
                .join(" ");
            let wrote_text = mgr.store.lock().ok().is_some_and(|mut store| {
                is_current()
                    && store
                        .get_unindexed_image(job.id)
                        .ok()
                        .flatten()
                        .is_some_and(|(_, path)| path == job.image_path)
                    && store.set_image_ocr_text(job.id, &extracted).unwrap_or(false)
            });
            if wrote_text {
                mgr.notify_changed();
            }
        }
        crate::ort_runtime::reclaim_os_memory();

        let cooldown = if job.is_backfill {
            OCR_BACKFILL_INTERVAL
        } else {
            OCR_LIVE_INTERVAL
        };
        if !wait_interruptible(lock, cv, &stop_flag, cooldown, job.is_backfill) {
            break;
        }
    }

    if let Some(mgr) = weak_mgr.upgrade() {
        mgr.ocr_worker_running.store(false, Ordering::SeqCst);
    }
}

fn write_clip_item_to_clipboard(item: &ClipItem, stored_hash: &str) -> Result<String, String> {
    match item.kind {
        ClipKind::Text => {
            if !item.has_placeholders {
                write_text_to_clipboard(&item.content)?;
                return Ok(stored_hash.to_string());
            }
            let resolved = snippet::expand_placeholders(&item.content);
            write_text_to_clipboard(&resolved)?;
            if resolved != item.content {
                Ok(hash_text(&resolved))
            } else {
                Ok(stored_hash.to_string())
            }
        }
        ClipKind::File => {
            write_files_to_clipboard(&file_paths(item))?;
            Ok(stored_hash.to_string())
        }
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
                    Ok(()) => return Ok(stored_hash.to_string()),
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

fn file_paths(item: &ClipItem) -> Cow<'_, [String]> {
    item.file_paths
        .as_deref()
        .map(Cow::Borrowed)
        .unwrap_or_else(|| Cow::Owned(store::parse_file_paths(&item.content)))
}

#[cfg(target_os = "macos")]
fn write_files_to_clipboard(paths: &[String]) -> Result<i64, String> {
    use std::ffi::CString;

    extern "C" {
        fn pinclip_core_write_clipboard_files(
            paths_utf8: *const std::ffi::c_char,
            change_count: *mut i64,
        ) -> i32;
    }

    if paths.is_empty() {
        return Err("No file paths to write".to_string());
    }
    let joined = paths.join("\n");
    let cstr = CString::new(joined).map_err(|_| "File path contains NUL byte".to_string())?;
    let mut change_count = 0;
    match unsafe { pinclip_core_write_clipboard_files(cstr.as_ptr(), &mut change_count) } {
        1 => Ok(change_count),
        -1 => Err("clipboard_files_unavailable".to_string()),
        -2 => Err("clipboard_file_access_denied".to_string()),
        _ => Err("Failed to write files to macOS pasteboard".to_string()),
    }
}

#[cfg(target_os = "windows")]
fn write_files_to_clipboard(paths: &[String]) -> Result<(), String> {
    use windows::core::{w, PCWSTR};
    use windows::Win32::Foundation::{HINSTANCE, HWND};
    use windows::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DestroyWindow, HMENU, HWND_MESSAGE, WINDOW_EX_STYLE, WINDOW_STYLE,
    };

    struct ClipboardOwner(HWND);
    impl Drop for ClipboardOwner {
        fn drop(&mut self) {
            let _ = unsafe { DestroyWindow(self.0) };
        }
    }

    const CF_HDROP: u32 = 15;
    const GMEM_MOVEABLE: u32 = 0x0002;
    const GMEM_ZEROINIT: u32 = 0x0040;

    #[repr(C)]
    struct DropFiles {
        p_files: u32,
        pt_x: i32,
        pt_y: i32,
        f_nc: i32,
        f_wide: i32,
    }

    #[link(name = "user32")]
    extern "system" {
        fn OpenClipboard(hwnd: *mut std::ffi::c_void) -> i32;
        fn CloseClipboard() -> i32;
        fn EmptyClipboard() -> i32;
        fn SetClipboardData(format: u32, hmem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GlobalAlloc(flags: u32, bytes: usize) -> *mut std::ffi::c_void;
        fn GlobalLock(hmem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
        fn GlobalUnlock(hmem: *mut std::ffi::c_void) -> i32;
        fn GlobalFree(hmem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    }

    if paths.is_empty() {
        return Err("No file paths to write".to_string());
    }
    let mut wide: Vec<u16> = Vec::new();
    for p in paths {
        wide.extend(p.encode_utf16());
        wide.push(0);
    }
    wide.push(0);

    let header_size = std::mem::size_of::<DropFiles>();
    let total_bytes = header_size + wide.len() * std::mem::size_of::<u16>();

    unsafe {
        let owner = ClipboardOwner(CreateWindowExW(
            WINDOW_EX_STYLE(0), w!("STATIC"), PCWSTR::null(), WINDOW_STYLE(0),
            0, 0, 0, 0, HWND_MESSAGE, HMENU::default(), HINSTANCE::default(), None,
        ).map_err(|err| format!("Failed to create Windows clipboard owner: {err}"))?);
        let hmem = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, total_bytes);
        if hmem.is_null() {
            return Err("GlobalAlloc failed for CF_HDROP".to_string());
        }
        let ptr = GlobalLock(hmem) as *mut u8;
        if ptr.is_null() {
            let _ = GlobalFree(hmem);
            return Err("GlobalLock failed for CF_HDROP".to_string());
        }
        let header = DropFiles {
            p_files: header_size as u32,
            pt_x: 0,
            pt_y: 0,
            f_nc: 0,
            f_wide: 1,
        };
        std::ptr::copy_nonoverlapping(&header as *const DropFiles as *const u8, ptr, header_size);
        std::ptr::copy_nonoverlapping(
            wide.as_ptr() as *const u8,
            ptr.add(header_size),
            wide.len() * std::mem::size_of::<u16>(),
        );
        let _ = GlobalUnlock(hmem);

        let mut opened = false;
        for attempt in 0..5 {
            if OpenClipboard(owner.0.0) != 0 {
                opened = true;
                break;
            }
            if attempt < 4 {
                std::thread::sleep(Duration::from_millis(25 * (attempt as u64 + 1)));
            }
        }
        if !opened {
            let _ = GlobalFree(hmem);
            return Err("Failed to open Windows clipboard".to_string());
        }
        if EmptyClipboard() == 0 {
            let _ = CloseClipboard();
            let _ = GlobalFree(hmem);
            return Err("Failed to empty Windows clipboard".to_string());
        }
        let res = SetClipboardData(CF_HDROP, hmem);
        let _ = CloseClipboard();
        if res.is_null() {
            let _ = GlobalFree(hmem);
            return Err("SetClipboardData(CF_HDROP) failed".to_string());
        }
    }
    Ok(())
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn write_files_to_clipboard(_paths: &[String]) -> Result<(), String> {
    Err("File clipboard not supported on this platform".to_string())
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

    #[test]
    fn live_ocr_jobs_prioritize_ahead_of_backfill_and_deduplicate() {
        let dir = std::env::temp_dir().join(format!(
            "pinclip_ocr_queue_test_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("temp dir");
        let settings = ClipboardSettings {
            index_image_ocr: true,
            ..Default::default()
        };
        let mgr = ClipboardManager::new(&dir, &settings).expect("manager");

        mgr.enqueue_ocr_job(1, "backfill_1.png".into(), true);
        mgr.enqueue_ocr_job(2, "backfill_2.png".into(), true);
        mgr.enqueue_ocr_job(3, "live_1.png".into(), false);
        mgr.enqueue_ocr_job(4, "live_2.png".into(), false);
        // Duplicate IDs should be ignored
        mgr.enqueue_ocr_job(3, "live_1_dup.png".into(), false);
        mgr.enqueue_ocr_job(1, "backfill_1_dup.png".into(), true);

        let ids: Vec<(i64, bool)> = mgr
            .ocr_queue
            .0
            .lock()
            .unwrap()
            .iter()
            .map(|j| (j.id, j.is_backfill))
            .collect();
        assert_eq!(ids, vec![(3, false), (4, false), (1, true), (2, true)]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wait_interruptible_wakes_immediately_on_stop_or_live_job() {
        let queue: OcrIndexQueue = Arc::new((Mutex::new(VecDeque::new()), Condvar::new()));
        let stop = Arc::new(AtomicBool::new(false));

        // Live job wakes a backfill cooldown immediately
        let q_clone = queue.clone();
        let stop_clone = stop.clone();
        let start = Instant::now();
        let handle = std::thread::spawn(move || {
            wait_interruptible(
                &q_clone.0,
                &q_clone.1,
                &stop_clone,
                Duration::from_secs(10),
                true,
            )
        });
        std::thread::sleep(Duration::from_millis(20));
        {
            let mut q = queue.0.lock().unwrap();
            q.push_front(OcrIndexJob {
                id: 99,
                image_path: "live.png".into(),
                is_backfill: false,
            });
            queue.1.notify_one();
        }
        assert!(handle.join().unwrap());
        assert!(start.elapsed() < Duration::from_secs(1));

        // Stop flag wakes immediately and returns false
        queue.0.lock().unwrap().clear();
        let q_clone = queue.clone();
        let stop_clone = stop.clone();
        let start = Instant::now();
        let handle = std::thread::spawn(move || {
            wait_interruptible(
                &q_clone.0,
                &q_clone.1,
                &stop_clone,
                Duration::from_secs(10),
                false,
            )
        });
        std::thread::sleep(Duration::from_millis(20));
        {
            let _q = queue.0.lock().unwrap();
            stop.store(true, Ordering::SeqCst);
            queue.1.notify_all();
        }
        assert!(!handle.join().unwrap());
        assert!(start.elapsed() < Duration::from_secs(1));
    }
}
