# PinClip — AI Agent & Engineering Guidelines

This repository implements **PinClip**, a high-performance, low-memory native desktop utility for **macOS (priority, arm64 + x86_64)** and **Windows (x64)** backed by a shared Rust core.

## 1. Repository Architecture

- `crates/pinclip-core` — Shared pure-Rust engine (SQLite WAL clipboard store & watcher, Apple Vision / WinRT OCR, translation plugin manager, shortcuts, settings).
- `crates/pinclip-ffi` — Stable C ABI static/dynamic bridge (`pinclip.h`) exposing `pinclip-core` to Swift and C#.
- `apps/macos` — Native **macOS 13.0+** client (**SwiftUI + AppKit**, unidirectional **MVVM + Coordinator**), statically linked against `apps/macos/Vendor/libpinclip_ffi.a`.
- `apps/windows` — Native **Windows (.NET 10 WPF)** client with Win11 Mica/Acrylic chrome.
- `shared/` — **Single Source of Truth** for cross-platform i18n text, design tokens, icons, plugin templates, and future animations.
- `src-tauri/` & `src/` — Legacy Tauri v2 version (reference only; active development happens in `crates/`, `shared/`, and `apps/`).

---

## 2. MANDATORY: Unified Shared Resources Rules (`shared/`)

All cross-platform text, colors, palettes, icon mappings, and plugin templates **MUST** live under `shared/` and be generated via `python3 shared/gen-resources.py`:

1. **NEVER hardcode user-facing bilingual text in Swift or C# source files.**
   - Do **not** write inline `locale.t("中文", "EN")`, `I18n.T("中文", "EN")`, or `isChinese ? "..." : "..."` for new UI copy.
   - Always add matching keys to **both** `shared/i18n/zh-CN.json` and `shared/i18n/en.json` (the generator fails on key mismatch).
   - Run `python3 shared/gen-resources.py` and reference:
     - **macOS (Swift)**: `locale.str(L10n.<Group>.<key>)` or `L10n.<Group>.<key>.resolve(isChinese: isChinese)`
     - **Windows (C#)**: `L10n.<PascalKey>`
2. **NEVER duplicate shared design tokens, palettes, icons, or plugin templates.**
   - Brand aurora, semantic `theme.light` / `theme.dark` colors, content-type colors, radii, spacing, type scale, shadows and motion (durations + springs) all belong in `shared/design/tokens.json` → `DesignTokens`.
     - **macOS (Swift)**: `DesignTokens.Theme.<Group>.<member>` returns a `ThemeColor` (`.dynamic` for auto appearance, `.cgColor(isDark:)` for CALayer); motion via `DesignTokens.Motion` + the `PinMotion` facade.
     - **Windows (C#)**: `DesignTokens.<Group>.<Name>` constants + brushes injected by `ThemeService` from `Generated/ThemeBrushes.xaml`.
   - Semantic theme keys are group-qualified (`card.rest`, `status.dangerSoft`, `control.keycap`). `windows_legacy_map` keeps the old `Pin*Brush` keys alive during migration — delete it only after every XAML style uses semantic keys.
   - Semantic icon mappings (macOS SF Symbols ↔ Windows Segoe Fluent glyphs) belong in `shared/icons/icons.json` → `PinClipIcons`.
   - Custom translator plugin presets belong in `shared/design/plugin_templates.json` → `SharedPluginTemplates`.
   - App icons live in `shared/icons/app/`. Future Lottie JSON animations belong in `shared/animations/`.
3. **NEVER hand-edit generated files**:
   - `apps/macos/Sources/PinClipMac/Generated/PinClipResources.swift`
   - `apps/windows/PinClip.Windows/Generated/PinClipResources.cs`
   - `apps/windows/PinClip.Windows/Generated/ThemeBrushes.xaml`
   - Keep `gen-resources.py` idempotent (write only when content changes so mtimes stay intact for 0ms incremental rebuilds) and keep Swift `L10n` as grouped `static let` structs (never a giant `switch` body).
   - `python3 shared/gen-resources.py --check` fails (exit 1) when any generated file is stale or tokens are inconsistent — use it in CI.
4. **UI / Motion Overhaul ("Vivid Glass")**: Any visual, theming, component, or animation work **MUST** follow [`docs/design-overhaul.md`](docs/design-overhaul.md) — read it first, tick completed `[ ]` items, and append new decisions to its Decision Log. All colors, spacing, radii, shadows, and motion durations/springs come from `shared/design/tokens.json` (never hardcoded in Swift/C#).
5. **Single Source of Truth for App Version (`VERSION`)**: Never hardcode app version strings (`0.2.0`, `v0.2`, etc.) in Swift, C#, Rust crates, build scripts, or CI workflows. Edit only root `VERSION` and run `python3 shared/gen-resources.py` (which syncs `Cargo.toml` `[workspace.package]` and generates `AppInfo.version` / `AppInfo.Version`). Build scripts (`build-macos.sh`, `build-windows.ps1`, `PinClip.Windows.csproj`, `installer.iss`) and `.github/workflows/build.yml` read `VERSION` automatically.

---

## 3. Performance, Memory & Platform Rules

- **macOS Minimum Target = `macOS 13.0+` (Ventura)** for both `arm64` and `x86_64`.
  - Do not use macOS 14-only APIs (`@Observable`, two-parameter `onChange(of:) { _, v in }`, `onKeyPress`, etc.) without `#available(macOS 14.0, *)`.
- **True Static Linking on macOS**:
  - `apps/macos/Package.swift` links `Vendor/libpinclip_ffi.a` directly with `-Xlinker -dead_strip`. Never revert to `-L... -lpinclip_ffi` (macOS `ld` prefers `.dylib` over `.a`).
  - `otool -L` on the macOS binary must reference **only** Apple `/System/Library/...` and `/usr/lib/...` libraries.
- **Zero-Leak Memory Discipline**:
  - Rust background threads calling Objective-C (`objc2` / `NSPasteboard` / `NSWorkspace`) **must** wrap calls in `objc2::rc::autoreleasepool`.
  - Keep `xcap` excluded on macOS (`#[cfg(not(target_os = "macos"))]`); macOS uses `/usr/sbin/screencapture`.
  - Window lifecycle in `AppCoordinator`: on-demand windows (`Editor`, `Translate`, `Pin`, `Settings`) must release ViewModels, images, and owned temp PNG files immediately on `windowWillClose`. The `Clipboard` panel hides for 0ms reopen and tears down ViewModel + `ThumbnailCache` after 120s idle.
  - All cross-layer closures, `NSWindowDelegate`, `DispatchQueue`, and FFI callbacks must avoid retain cycles (`[weak self]`).
- **120fps macOS UI Discipline**:
  - Long/variable-height scrolling lists (e.g. Clipboard history) must use **pure AppKit `NSTableView`** with physical cell reuse, O(1) cached heights, and a single table-level `NSTrackingArea` (never per-row `.shadow()` or `NSHostingView` inside cells).
  - Heavy drawing canvases (e.g. Screenshot Editor) must use AppKit `NSView` + offscreen `CGImage` compositing.
  - Settings sidebar uses native `NavigationSplitView` + `.listStyle(.sidebar)` hosted via `NSHostingController` (no static non-interactive labels inside `.toolbar` to stay clean with macOS Liquid Glass).

---

## 4. Common Commands

```bash
# Regenerate Swift + C# shared resources (0ms no-op when unchanged)
python3 shared/gen-resources.py

# Rust unit tests & strict Clippy
MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --workspace
MACOSX_DEPLOYMENT_TARGET=13.0 cargo clippy --workspace --all-targets -- -D warnings

# Fast incremental Debug run (macOS / Windows)
./apps/macos/dev-macos.sh
powershell -ExecutionPolicy Bypass -File apps/windows/dev-windows.ps1

# Universal (arm64 + x86_64) macOS .app / .dmg release build
./apps/macos/build-macos.sh --universal --dmg
```
