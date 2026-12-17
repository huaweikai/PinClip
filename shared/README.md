# PinClip Shared Resources

Single source of truth for cross-platform resources shared between **macOS (SwiftUI/AppKit)** and **Windows (.NET WPF)**:

- `i18n/zh-CN.json`, `i18n/en.json` — All UI strings (validated for key parity)
- `design/tokens.json` — Brand aurora, semantic `theme.light` / `theme.dark` colors, content-type colors, radii, spacing, type scale, shadows, motion (durations + springs), annotation palette, stroke presets
- `design/plugin_templates.json` — Built-in custom translator plugin JSON presets
- `icons/icons.json` — Semantic icon names mapped to macOS SF Symbols and Windows Segoe Fluent glyphs
- `icons/app/` — Unified app icon assets (`app-icon.png`, `icon.icns`, `icon.ico`)
- `animations/` — Reserved directory for future cross-platform Lottie JSON animations

## Token structure

- `brand.aurora.{start,mid,end,glow}` — each has `light` / `dark`; `brand.glow_opacity` holds the per-mode alpha.
- `theme.light` / `theme.dark` — group-qualified semantic keys (`surface.base`, `card.rest`, `border.divider`, `status.dangerSoft`, `input.focusRing`, `control.keycap`, …). The generator fails when the two key sets differ.
- `windows_legacy_map` — migration-only mapping from the old `Pin*Brush` keys to semantic keys. The generator emits **both** key sets so existing XAML keeps working; delete the map once all styles use semantic keys.
- Colors use `#RRGGBB` (opaque) or `#AARRGGBB` (with alpha).

## Regenerating Native Code

```bash
python3 shared/gen-resources.py           # regenerate only when content changed
python3 shared/gen-resources.py --check   # CI: fail when outputs are stale / tokens invalid
```

The generator writes target files **only when content changes** (preserving file mtimes for zero-cost incremental builds):
- `apps/macos/Sources/PinClipMac/Generated/PinClipResources.swift` — `L10n`, `DesignTokens` (`Aurora` / `Theme` / `ContentType` / `Radius` / `Space` / `TypeScale` / `Shadow` / `Motion`), `PinClipIcons`, `SharedPluginTemplates`
- `apps/windows/PinClip.Windows/Generated/PinClipResources.cs` — matching C# constants + `DarkBrushes` / `LightBrushes`
- `apps/windows/PinClip.Windows/Generated/ThemeBrushes.xaml` — ResourceDictionary with `theme.light` defaults for legacy + semantic brush keys (`ThemeService` overrides them at runtime)
