use std::sync::Arc;
use std::thread;
use std::time::Duration;

use arboard::Clipboard;
use tauri::{AppHandle, Emitter};

use super::store::{hash_image, hash_text};
use super::ClipboardManager;

const POLL_INTERVAL_MS: u64 = 350;
const MAX_IMAGE_PIXELS: usize = 33_177_600; // ~8K image safety cap

#[cfg(target_os = "macos")]
pub fn clipboard_change_count() -> Option<i64> {
    use objc2_app_kit::NSPasteboard;
    let pb = NSPasteboard::generalPasteboard();
    Some(pb.changeCount() as i64)
}

#[cfg(target_os = "windows")]
pub fn clipboard_change_count() -> Option<i64> {
    #[link(name = "user32")]
    extern "system" {
        fn GetClipboardSequenceNumber() -> u32;
    }
    Some(unsafe { GetClipboardSequenceNumber() } as i64)
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
pub fn clipboard_change_count() -> Option<i64> {
    None
}

pub fn spawn_listener(app: AppHandle, manager: Arc<ClipboardManager>) {
    thread::Builder::new()
        .name("pinclip-clipboard-watcher".to_string())
        .spawn(move || {
            let mut clipboard = Clipboard::new().ok();
            let mut last_seq = clipboard_change_count();

            // Capture current clipboard once on startup if it differs from our latest DB entry.
            if let Some(cb) = clipboard.as_mut() {
                if read_and_record(cb, &manager) {
                    let _ = app.emit("clipboard:changed", ());
                }
            }

            loop {
                thread::sleep(Duration::from_millis(POLL_INTERVAL_MS));

                // Fast path: if OS sequence counter hasn't changed, do zero work & zero allocations.
                if let Some(seq) = clipboard_change_count() {
                    if last_seq == Some(seq) {
                        continue;
                    }
                    last_seq = Some(seq);
                }

                if manager.is_capture_suppressed() {
                    continue;
                }

                if clipboard.is_none() {
                    clipboard = Clipboard::new().ok();
                }

                if let Some(cb) = clipboard.as_mut() {
                    if read_and_record(cb, &manager) {
                        let _ = app.emit("clipboard:changed", ());
                    }
                }
            }
        })
        .expect("failed to spawn clipboard watcher thread");
}

fn read_and_record(clipboard: &mut Clipboard, manager: &ClipboardManager) -> bool {
    if let Ok(text) = clipboard.get_text() {
        if !text.is_empty() {
            let hash = hash_text(&text);
            if manager.is_last_hash(&hash) {
                return false;
            }
            match manager.record_text(&text) {
                Ok(changed) => return changed,
                Err(err) => {
                    eprintln!("[PinClip] Failed to store text clipboard item: {err}");
                    return false;
                }
            }
        }
    }

    if let Ok(img) = clipboard.get_image() {
        let pixels = img.width.saturating_mul(img.height);
        if img.width > 0 && img.height > 0 && pixels <= MAX_IMAGE_PIXELS {
            let width = img.width as u32;
            let height = img.height as u32;
            let hash = hash_image(width, height, &img.bytes);
            if manager.is_last_hash(&hash) {
                return false;
            }
            match manager.record_image(width, height, &img.bytes) {
                Ok(changed) => return changed,
                Err(err) => {
                    eprintln!("[PinClip] Failed to store image clipboard item: {err}");
                    return false;
                }
            }
        }
    }

    false
}
