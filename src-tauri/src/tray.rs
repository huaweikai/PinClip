use tauri::{
    menu::{Menu, MenuItem, PredefinedMenuItem},
    tray::TrayIconBuilder,
    AppHandle,
};

use crate::{shortcuts, windows};

pub fn setup_tray(app: &AppHandle) -> tauri::Result<()> {
    let clipboard_item =
        MenuItem::with_id(app, "clipboard", "剪贴板历史 (Alt+V)", true, None::<&str>)?;
    let translate_item =
        MenuItem::with_id(app, "translate", "划词 / 文本翻译 (Alt+T)", true, None::<&str>)?;
    let screenshot_translate_item = MenuItem::with_id(
        app,
        "screenshot_translate",
        "截图翻译 (Alt+S)",
        true,
        None::<&str>,
    )?;
    let screenshot_item =
        MenuItem::with_id(app, "screenshot", "截图 & 贴图 (Alt+A)", true, None::<&str>)?;
    let sep1 = PredefinedMenuItem::separator(app)?;
    let settings_item = MenuItem::with_id(app, "settings", "设置与插件配置", true, None::<&str>)?;
    let sep2 = PredefinedMenuItem::separator(app)?;
    let quit_item = MenuItem::with_id(app, "quit", "退出 PinClip", true, None::<&str>)?;

    let menu = Menu::with_items(
        app,
        &[
            &clipboard_item,
            &translate_item,
            &screenshot_translate_item,
            &screenshot_item,
            &sep1,
            &settings_item,
            &sep2,
            &quit_item,
        ],
    )?;

    let mut builder = TrayIconBuilder::with_id("pinclip-tray")
        .menu(&menu)
        .show_menu_on_left_click(true)
        .tooltip("PinClip - 截图 · 翻译 · 剪贴板")
        .on_menu_event(|app, event| match event.id().as_ref() {
            "clipboard" => {
                let _ = windows::toggle_window(app, "clipboard");
            }
            "translate" => {
                let _ = windows::show_window(app, "translate");
            }
            "screenshot_translate" => {
                shortcuts::trigger_screenshot_translate(app);
            }
            "screenshot" => {
                let _ = windows::toggle_window(app, "screenshot");
            }
            "settings" => {
                let _ = windows::show_window(app, "settings");
            }
            "quit" => {
                app.exit(0);
            }
            _ => {}
        });

    if let Some(icon) = app.default_window_icon() {
        builder = builder.icon(icon.clone());
    }

    builder.build(app)?;
    Ok(())
}
