#[cfg(target_os = "macos")]
use std::sync::atomic::{AtomicI32, Ordering};
#[cfg(target_os = "windows")]
use std::sync::atomic::{AtomicIsize, Ordering};
use std::thread;
use std::time::Duration;

use arboard::Clipboard;

use super::listener::clipboard_change_count;
use super::ClipboardManager;

#[cfg(target_os = "macos")]
static PREVIOUS_APP_PID: AtomicI32 = AtomicI32::new(0);

#[cfg(target_os = "windows")]
static PREVIOUS_HWND: AtomicIsize = AtomicIsize::new(0);

/// Capture the currently frontmost external application / window before showing PinClip's panel.
#[cfg(target_os = "macos")]
pub fn capture_frontmost_app() {
    use objc2::rc::autoreleasepool;
    use objc2_app_kit::NSWorkspace;

    autoreleasepool(|_| {
        let workspace = NSWorkspace::sharedWorkspace();
        if let Some(app) = workspace.frontmostApplication() {
            let pid = app.processIdentifier();
            let self_pid = std::process::id() as i32;
            if pid > 0 && pid != self_pid {
                PREVIOUS_APP_PID.store(pid, Ordering::SeqCst);
            }
        }
    });
}

#[cfg(target_os = "windows")]
pub fn capture_frontmost_app() {
    use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};

    unsafe {
        let hwnd = GetForegroundWindow();
        if !hwnd.0.is_null() {
            let mut pid = 0u32;
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
            if pid != 0 && pid != std::process::id() {
                PREVIOUS_HWND.store(hwnd.0 as isize, Ordering::SeqCst);
            }
        }
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
pub fn capture_frontmost_app() {}

/// Restore focus to the previously frontmost external application / window.
#[cfg(target_os = "macos")]
pub fn restore_previous_app() {
    activate_macos_app(previous_app_pid());
}

#[cfg(target_os = "macos")]
pub(super) fn previous_app_pid() -> i32 {
    PREVIOUS_APP_PID.load(Ordering::SeqCst)
}

#[cfg(target_os = "macos")]
fn activate_macos_app(pid: i32) {
    use objc2::rc::autoreleasepool;
    use objc2_app_kit::{NSApplicationActivationOptions, NSRunningApplication};

    if pid > 0 {
        autoreleasepool(|_| {
            if let Some(app) = NSRunningApplication::runningApplicationWithProcessIdentifier(pid) {
                #[allow(deprecated)]
                let opts = NSApplicationActivationOptions::ActivateIgnoringOtherApps;
                let _ = app.activateWithOptions(opts);
            }
        });
    }
}

/// Paste only after the captured app is frontmost and while our file selection is still on the pasteboard.
#[cfg(target_os = "macos")]
pub(super) fn paste_macos_files(pid: i32, change_count: i64) -> super::PasteResult {
    use objc2::rc::autoreleasepool;
    use objc2_app_kit::NSWorkspace;

    let needs_permission = !check_accessibility(false);
    let mut result = super::PasteResult {
        pasted: false,
        needs_permission,
    };
    let is_current = || previous_app_pid() == pid && clipboard_change_count() == Some(change_count);
    let is_frontmost = || {
        autoreleasepool(|_| {
            NSWorkspace::sharedWorkspace()
                .frontmostApplication()
                .is_some_and(|app| app.processIdentifier() == pid)
        })
    };
    if pid <= 0 || !is_current() {
        return result;
    }
    if !is_frontmost() {
        activate_macos_app(pid);
    }
    if needs_permission {
        return result;
    }
    wait_for_macos_modifiers_release();

    // The caller runs this on a worker. Finder can take longer to activate across Spaces.
    for _ in 0..40 {
        if !is_current() {
            break;
        }
        if is_frontmost() {
            if is_current() {
                result.pasted = post_macos_keystroke(ShortcutKey::V, Some(pid));
            }
            break;
        }
        thread::sleep(Duration::from_millis(15));
    }
    result
}

#[cfg(target_os = "windows")]
pub fn restore_previous_app() {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::UI::WindowsAndMessaging::{IsWindow, SetForegroundWindow};

    let raw = PREVIOUS_HWND.load(Ordering::SeqCst);
    if raw != 0 {
        let hwnd = HWND(raw as *mut std::ffi::c_void);
        unsafe {
            if IsWindow(hwnd).as_bool() {
                let _ = SetForegroundWindow(hwnd);
            }
        }
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
pub fn restore_previous_app() {}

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

pub fn trigger_paste_async() -> bool {
    if !check_accessibility(false) {
        return false;
    }

    restore_previous_app();

    thread::spawn(|| {
        thread::sleep(Duration::from_millis(110));
        simulate_cmd_keystroke(ShortcutKey::V);
    });

    true
}

pub(super) fn prepare_paste_in_place() {
    #[cfg(target_os = "macos")]
    wait_for_macos_modifiers_release();
    #[cfg(target_os = "windows")]
    wait_and_clear_windows_modifiers();
}

/// Run on the serialized Paste Stack worker while it still owns the clipboard write.
pub(super) fn paste_in_place() {
    simulate_cmd_keystroke(ShortcutKey::V);
    // The destination processes the injected shortcut asynchronously.
    thread::sleep(Duration::from_millis(120));
}

pub fn capture_selected_text(clipboard_manager: &ClipboardManager) -> Option<String> {
    if !check_accessibility(false) {
        return None;
    }

    #[cfg(target_os = "windows")]
    if let Some(text) = capture_selected_text_uia() {
        return Some(text);
    }

    capture_selected_text_via_clipboard(clipboard_manager)
}

fn capture_selected_text_via_clipboard(clipboard_manager: &ClipboardManager) -> Option<String> {
    clipboard_manager.suppress_capture_for(Duration::from_millis(2000));

    let mut cb = Clipboard::new().ok()?;
    let prev_text = read_clipboard_text_with_retry(&mut cb, 3);

    #[cfg(target_os = "windows")]
    wait_and_clear_windows_modifiers();
    #[cfg(target_os = "macos")]
    wait_for_macos_modifiers_release();
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    thread::sleep(Duration::from_millis(35));

    clipboard_manager.suppress_capture_for(Duration::from_millis(1200));
    let seq_before = clipboard_change_count();
    simulate_cmd_keystroke(ShortcutKey::C);

    let mut changed = false;
    for _ in 0..18 {
        thread::sleep(Duration::from_millis(20));
        if let (Some(before), Some(now)) = (seq_before, clipboard_change_count()) {
            if now != before {
                changed = true;
                break;
            }
        } else if let Ok(curr) = cb.get_text() {
            if prev_text.as_deref() != Some(curr.as_str()) {
                changed = true;
                break;
            }
        }
    }

    if !changed {
        return None;
    }

    let selected = read_clipboard_text_with_retry(&mut cb, 5)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    if let Some(old) = prev_text {
        clipboard_manager.suppress_capture_for(Duration::from_millis(900));
        write_clipboard_text_with_retry(&mut cb, &old, 4);
    }

    selected
}

fn read_clipboard_text_with_retry(cb: &mut Clipboard, attempts: usize) -> Option<String> {
    for idx in 0..attempts {
        if let Ok(text) = cb.get_text() {
            return Some(text);
        }
        if idx + 1 < attempts {
            thread::sleep(Duration::from_millis(15));
        }
    }
    None
}

fn write_clipboard_text_with_retry(cb: &mut Clipboard, text: &str, attempts: usize) {
    for idx in 0..attempts {
        if cb.set_text(text.to_string()).is_ok() {
            return;
        }
        if idx + 1 < attempts {
            thread::sleep(Duration::from_millis(15));
        }
    }
}

#[cfg(target_os = "windows")]
fn capture_selected_text_uia() -> Option<String> {
    use windows::Win32::Foundation::{RPC_E_CHANGED_MODE, S_FALSE, S_OK};
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_ALL, COINIT_MULTITHREADED,
    };
    use windows::Win32::UI::Accessibility::{
        CUIAutomation, IUIAutomation, IUIAutomationTextPattern, IUIAutomationTextPattern2,
        UIA_TextPattern2Id, UIA_TextPatternId,
    };

    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let _com_guard = if hr == S_OK || hr == S_FALSE {
        ComGuard(true)
    } else if hr == RPC_E_CHANGED_MODE {
        ComGuard(false)
    } else {
        return None;
    };

    let automation: IUIAutomation =
        unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_ALL) }.ok()?;
    let element = unsafe { automation.GetFocusedElement() }.ok()?;

    let ranges = if let Ok(pattern) =
        unsafe { element.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) }
    {
        unsafe { pattern.GetSelection() }.ok()?
    } else if let Ok(pattern2) =
        unsafe { element.GetCurrentPatternAs::<IUIAutomationTextPattern2>(UIA_TextPattern2Id) }
    {
        unsafe { pattern2.GetSelection() }.ok()?
    } else {
        return None;
    };

    let len = unsafe { ranges.Length() }.ok()?;
    if len <= 0 {
        return None;
    }

    let mut parts = Vec::with_capacity(len as usize);
    for i in 0..len {
        let Ok(range) = (unsafe { ranges.GetElement(i) }) else {
            continue;
        };
        let Ok(bstr) = (unsafe { range.GetText(-1) }) else {
            continue;
        };
        let text = bstr.to_string();
        if !text.is_empty() {
            parts.push(text);
        }
    }

    let joined = parts.join("\n");
    let trimmed = joined.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

#[derive(Clone, Copy)]
enum ShortcutKey {
    C,
    V,
}

#[cfg(target_os = "macos")]
fn wait_for_macos_modifiers_release() {
    const K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE: i32 = 0;
    const K_MODIFIER_MASK: u64 = 0x0002_0000 // Shift
        | 0x0004_0000 // Control
        | 0x0008_0000 // Alternate (Option)
        | 0x0010_0000; // Command

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventSourceFlagsState(state_id: i32) -> u64;
    }

    for _ in 0..35 {
        let flags = unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE) };
        if (flags & K_MODIFIER_MASK) == 0 {
            thread::sleep(Duration::from_millis(18));
            return;
        }
        thread::sleep(Duration::from_millis(12));
    }
    thread::sleep(Duration::from_millis(20));
}

#[cfg(target_os = "macos")]
fn simulate_cmd_keystroke(key: ShortcutKey) {
    post_macos_keystroke(key, None);
}

#[cfg(target_os = "macos")]
fn post_macos_keystroke(key: ShortcutKey, target_pid: Option<i32>) -> bool {
    use std::ffi::c_void;

    const K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE: i32 = 1;
    const K_CG_EVENT_FLAG_MASK_COMMAND: u64 = 0x0010_0000;
    const K_CG_HID_EVENT_TAP: u32 = 0;

    let virtual_key: u16 = match key {
        ShortcutKey::C => 0x08,
        ShortcutKey::V => 0x09,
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
        fn CGEventPostToPid(pid: i32, event: *mut c_void);
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(cf: *const c_void);
    }

    unsafe {
        let source = CGEventSourceCreate(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE);
        let key_down = CGEventCreateKeyboardEvent(source, virtual_key, true);
        let key_up = CGEventCreateKeyboardEvent(source, virtual_key, false);

        let post = |event| match target_pid {
            Some(pid) => CGEventPostToPid(pid, event),
            None => CGEventPost(K_CG_HID_EVENT_TAP, event),
        };
        let sent = !key_down.is_null() && !key_up.is_null();
        if sent {
            CGEventSetFlags(key_down, K_CG_EVENT_FLAG_MASK_COMMAND);
            CGEventSetFlags(key_up, K_CG_EVENT_FLAG_MASK_COMMAND);
            post(key_down);
            thread::sleep(Duration::from_millis(18));
            post(key_up);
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
        sent
    }
}

#[cfg(target_os = "windows")]
fn is_vk_pressed(vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;
    unsafe { (GetAsyncKeyState(i32::from(vk.0)) as u16 & 0x8000) != 0 }
}

#[cfg(target_os = "windows")]
fn send_windows_key(
    vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY,
    key_up: bool,
) {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        MapVirtualKeyW, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYBD_EVENT_FLAGS,
        KEYEVENTF_KEYUP, MAPVK_VK_TO_VSC,
    };

    let scan = unsafe { MapVirtualKeyW(u32::from(vk.0), MAPVK_VK_TO_VSC) } as u16;
    let flags = if key_up {
        KEYEVENTF_KEYUP
    } else {
        KEYBD_EVENT_FLAGS(0)
    };

    let input = INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: scan,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    };

    unsafe {
        SendInput(&[input], std::mem::size_of::<INPUT>() as i32);
    }
}

#[cfg(target_os = "windows")]
fn wait_and_clear_windows_modifiers() {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        VK_CONTROL, VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN, VK_MENU, VK_RCONTROL, VK_RMENU,
        VK_RSHIFT, VK_RWIN, VK_SHIFT,
    };

    const ALL_MODIFIERS: [windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY; 11] = [
        VK_LMENU,
        VK_RMENU,
        VK_MENU,
        VK_LSHIFT,
        VK_RSHIFT,
        VK_SHIFT,
        VK_LCONTROL,
        VK_RCONTROL,
        VK_CONTROL,
        VK_LWIN,
        VK_RWIN,
    ];
    const CONFLICTING_MODIFIERS: [windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY; 6] = [
        VK_LMENU,
        VK_RMENU,
        VK_LSHIFT,
        VK_RSHIFT,
        VK_LWIN,
        VK_RWIN,
    ];

    if !ALL_MODIFIERS.iter().any(|&vk| is_vk_pressed(vk)) {
        return;
    }

    for _ in 0..38 {
        thread::sleep(Duration::from_millis(12));
        if !ALL_MODIFIERS.iter().any(|&vk| is_vk_pressed(vk)) {
            thread::sleep(Duration::from_millis(20));
            return;
        }
    }

    for &vk in &CONFLICTING_MODIFIERS {
        if is_vk_pressed(vk) {
            send_windows_key(vk, true);
        }
    }
    thread::sleep(Duration::from_millis(20));
}

#[cfg(target_os = "windows")]
fn simulate_cmd_keystroke(key: ShortcutKey) {
    use windows::Win32::UI::Input::KeyboardAndMouse::{VK_C, VK_CONTROL, VK_V};

    let vk_letter = match key {
        ShortcutKey::C => VK_C,
        ShortcutKey::V => VK_V,
    };

    wait_and_clear_windows_modifiers();

    send_windows_key(VK_CONTROL, false);
    thread::sleep(Duration::from_millis(15));
    send_windows_key(vk_letter, false);
    thread::sleep(Duration::from_millis(15));
    send_windows_key(vk_letter, true);
    thread::sleep(Duration::from_millis(15));
    send_windows_key(VK_CONTROL, true);
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn simulate_cmd_keystroke(_key: ShortcutKey) {}
