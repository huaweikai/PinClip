use tauri::{
    menu::{Menu, MenuItem, PredefinedMenuItem},
    tray::TrayIconBuilder,
    AppHandle, Wry,
};

use crate::shortcuts::{self, ShortcutConfig};
use crate::windows;

const TRAY_ID: &str = "pinclip-tray";

fn build_tray_menu(app: &AppHandle, cfg: &ShortcutConfig) -> tauri::Result<Menu<Wry>> {
    let clipboard_item = MenuItem::with_id(
        app,
        "clipboard",
        format!("剪贴板历史 ({})", cfg.clipboard),
        true,
        None::<&str>,
    )?;
    let translate_item = MenuItem::with_id(
        app,
        "translate",
        format!("划词 / 文本翻译 ({})", cfg.translate),
        true,
        None::<&str>,
    )?;
    let screenshot_translate_item = MenuItem::with_id(
        app,
        "screenshot_translate",
        format!("截图翻译 ({})", cfg.screenshot_translate),
        true,
        None::<&str>,
    )?;
    let screenshot_item = MenuItem::with_id(
        app,
        "screenshot",
        format!("截图 & 贴图 ({})", cfg.screenshot),
        true,
        None::<&str>,
    )?;
    let sep1 = PredefinedMenuItem::separator(app)?;
    let settings_item = MenuItem::with_id(app, "settings", "设置与插件配置", true, None::<&str>)?;
    let sep2 = PredefinedMenuItem::separator(app)?;
    let quit_item = MenuItem::with_id(app, "quit", "退出 PinClip", true, None::<&str>)?;

    Menu::with_items(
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
    )
}

pub fn setup_tray(app: &AppHandle, cfg: &ShortcutConfig) -> tauri::Result<()> {
    let menu = build_tray_menu(app, cfg)?;

    let mut builder = TrayIconBuilder::with_id(TRAY_ID)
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
                shortcuts::trigger_screenshot_annotate(app);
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

pub fn refresh_tray_menu(app: &AppHandle, cfg: &ShortcutConfig) -> tauri::Result<()> {
    if let Some(tray) = app.tray_by_id(TRAY_ID) {
        let menu = build_tray_menu(app, cfg)?;
        tray.set_menu(Some(menu))?;
    }
    Ok(())
}
