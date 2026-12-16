# PinClip Shared Resources

Single source of truth for cross-platform resources shared between **macOS (SwiftUI/AppKit)** and **Windows (.NET WPF)**:

- `i18n/zh-CN.json`, `i18n/en.json` — All UI strings (validated for key parity)
- `design/tokens.json` — Brand colors, Light/Dark theme palettes, annotation palette, stroke presets, radii
- `design/plugin_templates.json` — Built-in custom translator plugin JSON presets
- `icons/icons.json` — Semantic icon names mapped to macOS SF Symbols and Windows Segoe Fluent glyphs
- `icons/app/` — Unified app icon assets (`app-icon.png`, `icon.icns`, `icon.ico`)
- `animations/` — Reserved directory for future cross-platform Lottie JSON animations

## Regenerating Native Code

```bash
python3 shared/gen-resources.py
```

The generator writes target files **only when content changes** (preserving file mtimes for zero-cost incremental builds):
- `apps/macos/Sources/PinClipMac/Generated/PinClipResources.swift`
- `apps/windows/PinClip.Windows/Generated/PinClipResources.cs`
