use std::sync::atomic::{AtomicI32, Ordering};
use std::thread;
use std::time::Duration;

use arboard::Clipboard;

use super::listener::clipboard_change_count;
use super::ClipboardManager;

static PREVIOUS_APP_PID: AtomicI32 = AtomicI32::new(0);

/// Capture the currently frontmost external application before showing the clipboard panel.
#[cfg(target_os = "macos")]
pub fn capture_frontmost_app() {
    use objc2_app_kit::NSWorkspace;

    let workspace = NSWorkspace::sharedWorkspace();
    if let Some(app) = workspace.frontmostApplication() {
        let pid = app.processIdentifier();
        let self_pid = std::process::id() as i32;
        if pid > 0 && pid != self_pid {
            PREVIOUS_APP_PID.store(pid, Ordering::SeqCst);
        }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn capture_frontmost_app() {}

/// Restore focus to the previously frontmost application on macOS.
#[cfg(target_os = "macos")]
pub fn restore_previous_app() {
    use objc2_app_kit::{NSApplicationActivationOptions, NSRunningApplication};

    let pid = PREVIOUS_APP_PID.load(Ordering::SeqCst);
    if pid > 0 {
        if let Some(app) = NSRunningApplication::runningApplicationWithProcessIdentifier(pid) {
            #[allow(deprecated)]
            let opts = NSApplicationActivationOptions::ActivateIgnoringOtherApps;
            let _ = app.activateWithOptions(opts);
        }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn restore_previous_app() {}

/// Check whether synthetic keyboard events are permitted by the OS.
/// On macOS, when `prompt` is true, triggers the system Accessibility prompt.
#[cfg(target_os = "macos")]
pub fn check_accessibility(prompt: bool) -> bool {
    use std::ffi::c_void;

    #[link(name = "ApplicationServices", kind = "framework")]
    extern "C" {
        fn AXIsProcessTrusted() -> bool;
        fn AXIsProcessTrustedWithOptions(options: *const c_void) -> bool;
        static kAXTrustedCheckOptionPrompt: *const c_void;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFBooleanTrue: *const c_void;
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        fn CFDictionaryCreate(
            allocator: *const c_void,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> *const c_void;
        fn CFRelease(cf: *const c_void);
    }

    unsafe {
        if !prompt {
            return AXIsProcessTrusted();
        }
        let keys = [kAXTrustedCheckOptionPrompt];
        let values = [kCFBooleanTrue];
        let options = CFDictionaryCreate(
            std::ptr::null(),
            keys.as_ptr(),
            values.as_ptr(),
            1,
            &kCFTypeDictionaryKeyCallBacks as *const c_void,
            &kCFTypeDictionaryValueCallBacks as *const c_void,
        );
        let trusted = AXIsProcessTrustedWithOptions(options);
        if !options.is_null() {
            CFRelease(options);
        }
        trusted
    }
}

#[cfg(not(target_os = "macos"))]
pub fn check_accessibility(_prompt: bool) -> bool {
    true
}

/// Schedule a Cmd+V (macOS) or Ctrl+V (Windows) synthetic paste shortly after focus returns.
pub fn trigger_paste_async() -> bool {
    if !check_accessibility(false) {
        return false;
    }

    restore_previous_app();

    thread::spawn(|| {
        // Give the OS a brief moment to finish switching focus back to the previous app.
        thread::sleep(Duration::from_millis(110));
        simulate_cmd_keystroke(ShortcutKey::V);
    });

    true
}

/// Temporarily copies the currently selected text in the active application (via Cmd+C / Ctrl+C),
/// without polluting clipboard history and restoring the previous clipboard text afterwards.
pub fn capture_selected_text(clipboard_manager: &ClipboardManager) -> Option<String> {
    if !check_accessibility(false) {
        return None;
    }

    clipboard_manager.suppress_capture_for(Duration::from_millis(900));

    let mut cb = Clipboard::new().ok()?;
    let seq_before = clipboard_change_count();
    let prev_text = cb.get_text().ok();

    // Small settle delay so the user's global hotkey modifiers don't bleed into Cmd+C.
    thread::sleep(Duration::from_millis(35));
    simulate_cmd_keystroke(ShortcutKey::C);

    let mut changed = false;
    for _ in 0..10 {
        thread::sleep(Duration::from_millis(22));
        if let (Some(before), Some(now)) = (seq_before, clipboard_change_count()) {
            if now != before {
                changed = true;
                break;
            }
        } else {
            // Fallback when OS has no sequence counter (Linux)
            if let Ok(curr) = cb.get_text() {
                if prev_text.as_deref() != Some(curr.as_str()) {
                    changed = true;
                    break;
                }
            }
        }
    }

    if !changed {
        return None;
    }

    let selected = cb
        .get_text()
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    // Restore previous plain text clipboard if there was one.
    if let Some(old) = prev_text {
        let _ = cb.set_text(old);
    }

    selected
}

#[derive(Clone, Copy)]
enum ShortcutKey {
    C,
    V,
}

#[cfg(target_os = "macos")]
fn simulate_cmd_keystroke(key: ShortcutKey) {
    use std::ffi::c_void;

    const K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE: i32 = 1;
    const K_CG_EVENT_FLAG_MASK_COMMAND: u64 = 0x0010_0000;
    const K_CG_HID_EVENT_TAP: u32 = 0;

    let virtual_key: u16 = match key {
        ShortcutKey::C => 0x08, // kVK_ANSI_C
        ShortcutKey::V => 0x09, // kVK_ANSI_V
    };

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventSourceCreate(state_id: i32) -> *mut c_void;
        fn CGEventCreateKeyboardEvent(
            source: *mut c_void,
            virtual_key: u16,
            key_down: bool,
        ) -> *mut c_void;
        fn CGEventSetFlags(event: *mut c_void, flags: u64);
        fn CGEventPost(tap: u32, event: *mut c_void);
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(cf: *const c_void);
    }

    unsafe {
        let source = CGEventSourceCreate(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE);
        let key_down = CGEventCreateKeyboardEvent(source, virtual_key, true);
        let key_up = CGEventCreateKeyboardEvent(source, virtual_key, false);

        if !key_down.is_null() && !key_up.is_null() {
            CGEventSetFlags(key_down, K_CG_EVENT_FLAG_MASK_COMMAND);
            CGEventSetFlags(key_up, K_CG_EVENT_FLAG_MASK_COMMAND);
            CGEventPost(K_CG_HID_EVENT_TAP, key_down);
            thread::sleep(Duration::from_millis(18));
            CGEventPost(K_CG_HID_EVENT_TAP, key_up);
        }

        if !key_down.is_null() {
            CFRelease(key_down as *const c_void);
        }
        if !key_up.is_null() {
            CFRelease(key_up as *const c_void);
        }
        if !source.is_null() {
            CFRelease(source as *const c_void);
        }
    }
}

#[cfg(target_os = "windows")]
fn simulate_cmd_keystroke(key: ShortcutKey) {
    const INPUT_KEYBOARD: u32 = 1;
    const KEYEVENTF_KEYUP: u32 = 0x0002;
    const VK_CONTROL: u16 = 0x11;

    let vk_letter: u16 = match key {
        ShortcutKey::C => 0x43,
        ShortcutKey::V => 0x56,
    };

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct KeybdInput {
        w_vk: u16,
        w_scan: u16,
        dw_flags: u32,
        time: u32,
        dw_extra_info: usize,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct MouseInput {
        dx: i32,
        dy: i32,
        mouse_data: u32,
        dw_flags: u32,
        time: u32,
        dw_extra_info: usize,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    union InputUnion {
        ki: KeybdInput,
        _mi: MouseInput,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Input {
        r#type: u32,
        u: InputUnion,
    }

    #[link(name = "user32")]
    extern "system" {
        fn SendInput(c_inputs: u32, p_inputs: *const Input, cb_size: i32) -> u32;
    }

    let make_key = |vk: u16, flags: u32| Input {
        r#type: INPUT_KEYBOARD,
        u: InputUnion {
            ki: KeybdInput {
                w_vk: vk,
                w_scan: 0,
                dw_flags: flags,
                time: 0,
                dw_extra_info: 0,
            },
        },
    };

    let inputs = [
        make_key(VK_CONTROL, 0),
        make_key(vk_letter, 0),
        make_key(vk_letter, KEYEVENTF_KEYUP),
        make_key(VK_CONTROL, KEYEVENTF_KEYUP),
    ];

    unsafe {
        SendInput(
            inputs.len() as u32,
            inputs.as_ptr(),
            std::mem::size_of::<Input>() as i32,
        );
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn simulate_cmd_keystroke(_key: ShortcutKey) {}
