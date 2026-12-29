#!/usr/bin/env python3
"""
PinClip Cross-Platform Resource Code Generator (macOS Swift + Windows C# + WPF XAML).
Single source of truth under shared/:
  - shared/i18n/{zh-CN,en}.json
  - shared/design/tokens.json
  - shared/design/plugin_templates.json
  - shared/icons/icons.json
  - shared/animations/*.json (reserved for optional Lottie assets)

Writes target files ONLY when generated content changes (0ms incremental rebuild when untouched).
Usage:
  python3 shared/gen-resources.py           # regenerate when needed
  python3 shared/gen-resources.py --check   # fail (exit 1) when any output is stale, never writes
"""

from __future__ import annotations

import json
import pathlib
import re
import sys
from typing import Any

ROOT = pathlib.Path(__file__).resolve().parent.parent
SHARED = ROOT / "shared"
VERSION_FILE = ROOT / "VERSION"
CARGO_TOML = ROOT / "Cargo.toml"
REPO_URL = "https://github.com/huaweikai/PinClip"
SWIFT_OUT = ROOT / "apps/macos/Sources/PinClipMac/Generated/PinClipResources.swift"
CSHARP_OUT = ROOT / "apps/windows/PinClip.Windows/Generated/PinClipResources.cs"
XAML_OUT = ROOT / "apps/windows/PinClip.Windows/Generated/ThemeBrushes.xaml"
TOKENS_XAML_OUT = ROOT / "apps/windows/PinClip.Windows/Generated/Tokens.xaml"

SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$")


def load_version() -> str:
    if not VERSION_FILE.exists():
        raise FileNotFoundError(f"Missing root VERSION file: {VERSION_FILE}")
    raw = VERSION_FILE.read_text(encoding="utf-8").strip().lstrip("vV")
    if not SEMVER_RE.match(raw):
        raise ValueError(f"Invalid semantic version in VERSION: '{raw}'")
    return raw


def sync_workspace_cargo_toml(version: str) -> str:
    """Returns updated Cargo.toml text with `[workspace.package] version` synced to `VERSION`."""
    content = CARGO_TOML.read_text(encoding="utf-8")
    pattern = re.compile(r'(\[workspace\.package\][^\[]*?^version\s*=\s*")[^"]+(")', re.MULTILINE | re.DOTALL)
    updated, count = pattern.subn(rf"\g<1>{version}\g<2>", content, count=1)
    if count != 1:
        raise ValueError("Could not locate [workspace.package] version in root Cargo.toml")
    return updated


SWIFT_KEYWORDS = {
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
    "func", "import", "init", "inout", "internal", "let", "open", "operator",
    "private", "precedencegroup", "protocol", "public", "rethrows", "static",
    "struct", "subscript", "typealias", "var", "break", "case", "catch",
    "continue", "default", "defer", "do", "else", "fallthrough", "for",
    "guard", "if", "in", "is", "nil", "precedencegroup", "repeat", "return",
    "switch", "throw", "where", "while", "as", "false", "self", "Self", "super",
    "throws", "true", "try",
}


def swift_ident(name: str) -> str:
    return "`" + name + "`" if name in SWIFT_KEYWORDS else name


def to_camel(snake: str) -> str:
    parts = [p for p in snake.split("_") if p]
    if not parts:
        return snake
    return parts[0] + "".join(p.capitalize() for p in parts[1:])


def to_pascal(snake: str) -> str:
    return "".join(p.capitalize() for p in snake.split("_") if p)


def dotted_to_pascal(dotted: str) -> str:
    return "".join(to_pascal(seg) for seg in dotted.split("."))


def parse_hex(hex_str: str) -> tuple[int, int, int, int]:
    """Parses #RRGGBB or #AARRGGBB -> (A, R, G, B)."""
    s = hex_str.strip().lstrip("#")
    if len(s) == 6:
        r = int(s[0:2], 16)
        g = int(s[2:4], 16)
        b = int(s[4:6], 16)
        return (255, r, g, b)
    if len(s) == 8:
        a = int(s[0:2], 16)
        r = int(s[2:4], 16)
        g = int(s[4:6], 16)
        b = int(s[6:8], 16)
        return (a, r, g, b)
    raise ValueError(f"Unsupported hex color: {hex_str}")


def swift_escape(s: str) -> str:
    out = []
    for ch in s:
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        else:
            out.append(ch)
    return "".join(out)


def csharp_escape(s: str) -> str:
    out = []
    for ch in s:
        code = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif 0xE000 <= code <= 0xF8FF:
            out.append(f"\\u{code:04X}")
        else:
            out.append(ch)
    return "".join(out)


def load_json(rel: str) -> Any:
    return json.loads((SHARED / rel).read_text(encoding="utf-8"))


def scan_animations() -> list[str]:
    anim_dir = SHARED / "animations"
    if not anim_dir.exists():
        return []
    return sorted(p.stem for p in anim_dir.glob("*.json"))


# ---------------------------------------------------------------------------
# Token helpers
# ---------------------------------------------------------------------------


def swift_nscolor(hex_str: str) -> str:
    a, r, g, b = parse_hex(hex_str)
    return (
        f"NSColor(srgbRed: {r / 255.0:.4f}, green: {g / 255.0:.4f}, "
        f"blue: {b / 255.0:.4f}, alpha: {a / 255.0:.4f})"
    )


def csharp_color(hex_str: str) -> str:
    a, r, g, b = parse_hex(hex_str)
    if a == 255:
        return f"MediaColor.FromRgb(0x{r:02X}, 0x{g:02X}, 0x{b:02X})"
    return f"MediaColor.FromArgb(0x{a:02X}, 0x{r:02X}, 0x{g:02X}, 0x{b:02X})"


def xaml_color(hex_str: str) -> str:
    a, r, g, b = parse_hex(hex_str)
    return f"#{a:02X}{r:02X}{g:02X}{b:02X}"


def beautify_gradient(preset: dict[str, Any], tokens: dict[str, Any]) -> list[tuple[float, str]]:
    aurora = tokens["brand"]["aurora"]
    return [
        (location, aurora[color.split(".", 1)[1]]["light"] if color.startswith("aurora.") else color)
        for location, color in preset["gradient"]
    ]


def swift_weight(weight: str) -> str:
    mapping = {
        "regular": ".regular",
        "medium": ".medium",
        "semibold": ".semibold",
        "bold": ".bold",
    }
    if weight not in mapping:
        raise ValueError(f"Unsupported font weight: {weight}")
    return mapping[weight]


def csharp_weight(weight: str) -> str:
    return to_pascal(weight)


def semantic_brush_key(dotted: str) -> str:
    """card.rest -> PinCardRestBrush"""
    return f"Pin{dotted_to_pascal(dotted)}Brush"


def validate_tokens(tokens: dict[str, Any]) -> list[str]:
    errors: list[str] = []

    theme = tokens.get("theme")
    if not isinstance(theme, dict) or "light" not in theme or "dark" not in theme:
        return ["tokens.theme must contain both 'light' and 'dark'"]

    light_keys = set(theme["light"].keys())
    dark_keys = set(theme["dark"].keys())
    if light_keys != dark_keys:
        errors.append(
            f"theme light/dark key mismatch! only in light: {sorted(light_keys - dark_keys)}, "
            f"only in dark: {sorted(dark_keys - light_keys)}"
        )

    for mode in ("light", "dark"):
        for key, value in theme[mode].items():
            if "." not in key:
                errors.append(f"theme.{mode} key '{key}' must be group-qualified (e.g. 'card.rest')")
            try:
                parse_hex(value)
            except ValueError as exc:
                errors.append(f"theme.{mode}.{key}: {exc}")

    legacy = tokens.get("windows_legacy_map", {})
    for legacy_key, semantic_key in legacy.items():
        if semantic_key not in light_keys:
            errors.append(f"windows_legacy_map['{legacy_key}'] -> unknown semantic key '{semantic_key}'")

    # Brush key collisions: two distinct semantic tokens must never derive the
    # same resource key, and a legacy key must not shadow a different token.
    derived: dict[str, str] = {}
    for dotted in sorted(light_keys):
        brush_key = semantic_brush_key(dotted)
        if brush_key in derived:
            errors.append(
                f"semantic tokens '{derived[brush_key]}' and '{dotted}' both map "
                f"to brush key '{brush_key}'"
            )
        derived[brush_key] = dotted
    for legacy_key, semantic_key in legacy.items():
        owner = derived.get(legacy_key)
        if owner is not None and owner != semantic_key:
            errors.append(
                f"windows_legacy_map['{legacy_key}'] collides with semantic token "
                f"'{owner}' (both resolve to brush key '{legacy_key}')"
            )

    aurora = tokens.get("brand", {}).get("aurora", {})
    for stop in ("start", "mid", "end", "glow"):
        entry = aurora.get(stop)
        if not isinstance(entry, dict) or "light" not in entry or "dark" not in entry:
            errors.append(f"brand.aurora.{stop} must define both 'light' and 'dark'")

    for name, hex_val in tokens.get("content_types", {}).items():
        try:
            parse_hex(hex_val)
        except ValueError as exc:
            errors.append(f"content_types.{name}: {exc}")

    beautify = tokens["capture_beautify"]
    for name, style in beautify["presets"].items():
        try:
            stops = beautify_gradient(style, tokens)
            locations = [location for location, _ in stops]
            if locations and (locations != sorted(set(locations)) or locations[0] != 0 or locations[-1] != 1):
                errors.append(f"capture_beautify.{name}: gradient stops must increase from 0 to 1")
            for color in [style["veil"], style["border"], style["shadow"], *(color for _, color in stops)]:
                parse_hex(color)
        except (KeyError, ValueError) as exc:
            errors.append(f"capture_beautify.{name}: {exc}")

    return errors


VALID_ICON_MOTIONS = (
    "bounce",
    "copy",
    "blink",
    "wiggle",
    "tilt",
    "pin",
    "trash",
    "launch",
    "drop",
    "tiltLeft",
    "tiltRight",
    "spin",
    "flip",
    "nudgeUp",
    "nudgeDown",
)


def validate_vectors(vectors: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    for name, spec in vectors.items():
        if not isinstance(spec, dict):
            errors.append(f"vectors.{name}: must be an object")
            continue
        motion = spec.get("motion", "bounce")
        if motion not in VALID_ICON_MOTIONS:
            errors.append(f"vectors.{name}: unknown motion '{motion}'")
        base = spec.get("base", [])
        accent = spec.get("accent", [])
        if not isinstance(base, list) or not isinstance(accent, list):
            errors.append(f"vectors.{name}: base and accent must be lists of SVG path strings")
        elif not base and not accent:
            errors.append(f"vectors.{name}: must contain at least one path in base or accent")
    return errors


# ---------------------------------------------------------------------------
# Swift
# ---------------------------------------------------------------------------


def generate_swift(
    version: str,
    zh: dict[str, str],
    en: dict[str, str],
    tokens: dict[str, Any],
    icons: dict[str, dict[str, str]],
    vectors: dict[str, dict[str, Any]],
    templates: list[dict[str, Any]],
    animations: list[str],
) -> str:
    lines: list[str] = [
        "// AUTO-GENERATED BY shared/gen-resources.py — DO NOT EDIT DIRECTLY.",
        "// Source of truth: VERSION, shared/i18n, shared/design, shared/icons, shared/animations",
        "",
        "import AppKit",
        "import SwiftUI",
        "",
        "enum AppInfo {",
        f'    static let version = "{swift_escape(version)}"',
        f'    static let displayVersion = "v{swift_escape(version)}"',
        f'    static let repoUrl = "{swift_escape(REPO_URL)}"',
        "}",
        "",
        "struct L10nText {",
        "    let zh: String",
        "    let en: String",
        "",
        "    @inline(__always)",
        "    func resolve(isChinese: Bool) -> String {",
        "        isChinese ? zh : en",
        "    }",
        "}",
        "",
        "enum L10n {",
    ]

    # Group i18n keys by their first snake_case prefix (e.g. menu_*, settings_*, editor_*)
    # so there is never a giant switch statement or monolithic function body.
    grouped: dict[str, list[tuple[str, str]]] = {}
    for key in zh:
        if "_" in key:
            prefix, rest = key.split("_", 1)
        else:
            prefix, rest = "general", key
        grouped.setdefault(prefix, []).append((key, rest))

    for prefix, entries in grouped.items():
        lines.append(f"    enum {to_pascal(prefix)} {{")
        for full_key, rest in entries:
            z = swift_escape(zh[full_key])
            e = swift_escape(en[full_key])
            lines.append(f'        static let {swift_ident(to_camel(rest))} = L10nText(zh: "{z}", en: "{e}")')
        lines.append("    }")
        lines.append("")

    lines.append("}")
    lines.append("")

    # ---------------- Design Tokens ----------------
    aurora = tokens["brand"]["aurora"]
    glow_opacity = tokens["brand"]["glow_opacity"]
    light = tokens["theme"]["light"]
    dark = tokens["theme"]["dark"]

    lines.append("enum DesignTokens {")
    lines.append("    // Legacy aliases kept for incremental migration (values identical to pre-Vivid-Glass tokens).")
    lines.append("    static let brandGradientStart = Color(nsColor: Aurora.start.light)")
    lines.append("    static let brandGradientEnd = Color(nsColor: Aurora.mid.light)")
    lines.append("    static let accentLight = Color(nsColor: Theme.Accent.fg.light)")
    lines.append("    static let accentDark = Color(nsColor: Theme.Accent.fg.dark)")
    lines.append("    static let cardRadius: CGFloat = Radius.card")
    lines.append("    static let controlRadius: CGFloat = Radius.control")
    lines.append("    static let pinWindowRadius: CGFloat = Radius.pinWindow")
    lines.append("")
    lines.append("    static let annotationPalette: [NSColor] = [")
    for entry in tokens["annotation_palette"]:
        lines.append(f'        {swift_nscolor(entry["hex"])}, // {entry["name"]}')
    lines.append("    ]")
    lines.append("")
    lines.append("    static let strokePresets: [(label: String, width: CGFloat)] = [")
    for preset in tokens["stroke_presets"]:
        lines.append(f'        ("{swift_escape(preset["label"])}", {float(preset["width"]):.1f}),')
    lines.append("    ]")
    lines.append("")

    # Aurora
    lines.append("    enum Aurora {")
    for stop in ("start", "mid", "end", "glow"):
        entry = aurora[stop]
        lines.append("        static let " + stop + " = ThemeColor(")
        lines.append(f'            light: {swift_nscolor(entry["light"])},')
        lines.append(f'            dark: {swift_nscolor(entry["dark"])}')
        lines.append("        )")
    lines.append(f"        static let glowOpacityLight: CGFloat = {float(glow_opacity['light']):.2f}")
    lines.append(f"        static let glowOpacityDark: CGFloat = {float(glow_opacity['dark']):.2f}")
    lines.append("    }")
    lines.append("")

    lines.append("    enum PasteStack {")
    for name, value in tokens["paste_stack"].items():
        lines.append(f"        static let {to_camel(name)}: CGFloat = {value}")
    lines.append("    }")
    lines.append("")

    beautify = tokens["capture_beautify"]
    lines.append("    enum CaptureBeautify {")
    lines.append("        struct Style {")
    lines.append("            let gradient: [(location: CGFloat, color: NSColor)]")
    for field in ("veil", "border", "shadow"):
        lines.append(f"            let {field}: NSColor")
    lines.append("        }")
    lines.append("")
    for name, value in beautify["metrics"].items():
        kind = "Int" if name == "shadow_layers" else "CGFloat"
        lines.append(f"        static let {to_camel(name)}: {kind} = {value}")
    lines.append(f'        static let cardFill = {swift_nscolor(beautify["card_fill"])}')
    for name, style in beautify["presets"].items():
        lines.append(f"        static let {to_camel(name)} = Style(")
        lines.append("            gradient: [")
        for location, color in beautify_gradient(style, tokens):
            lines.append(f"                ({location}, {swift_nscolor(color)}),")
        lines.append("            ],")
        lines.append(f'            veil: {swift_nscolor(style["veil"])},')
        lines.append(f'            border: {swift_nscolor(style["border"])},')
        lines.append(f'            shadow: {swift_nscolor(style["shadow"])}')
        lines.append("        )")
    lines.append("    }")
    lines.append("")

    # Semantic theme colors, grouped by dotted prefix
    theme_groups: dict[str, list[tuple[str, str]]] = {}
    for dotted in light:
        group, member = dotted.split(".", 1)
        theme_groups.setdefault(group, []).append((member, dotted))

    lines.append("    enum Theme {")
    for group, members in theme_groups.items():
        lines.append(f"        enum {to_pascal(group)} {{")
        for member, dotted in members:
            lines.append(f"            static let {swift_ident(to_camel(member))} = ThemeColor(")
            lines.append(f"                light: {swift_nscolor(light[dotted])},")
            lines.append(f"                dark: {swift_nscolor(dark[dotted])}")
            lines.append("            )")
        lines.append("        }")
        lines.append("")
    lines.append("    }")
    lines.append("")

    # Content type colors
    lines.append("    enum ContentType {")
    for name, hex_val in tokens["content_types"].items():
        lines.append(f"        static let {swift_ident(to_camel(name))} = {swift_nscolor(hex_val)}")
    lines.append("    }")
    lines.append("")

    # Radii
    lines.append("    enum Radius {")
    for name, value in tokens["radii"].items():
        lines.append(f"        static let {swift_ident(to_camel(name))}: CGFloat = {value}")
    lines.append("    }")
    lines.append("")

    # Spacing
    lines.append("    enum Space {")
    for name, value in tokens["spacing"].items():
        lines.append(f"        static let s{name}: CGFloat = {value}")
    lines.append("    }")
    lines.append("")

    # Type scale
    lines.append("    enum TypeScale {")
    for name, spec in tokens["type"].items():
        mono = ", mono: true" if spec.get("mono") else ""
        lines.append(
            f"        static let {swift_ident(to_camel(name))} = TypeSpec("
            f"size: {spec['size']}, weight: {swift_weight(spec['weight'])}{mono})"
        )
    lines.append("    }")
    lines.append("")

    # Shadows
    lines.append("    enum Shadow {")
    for name, spec in tokens["shadow"].items():
        lines.append(
            f"        static let {swift_ident(to_camel(name))} = ShadowSpec("
            f"y: {spec['y']}, blur: {spec['blur']}, opacity: {float(spec['opacity']):.2f})"
        )
    lines.append("    }")
    lines.append("")

    # Motion
    duration = tokens["motion"]["duration"]
    lines.append("    enum Motion {")
    lines.append("        enum Duration {")
    for name, ms in duration.items():
        if name == "stagger_max":
            lines.append(f"            static let staggerMax: Int = {int(ms)}")
        else:
            lines.append(
                f"            static let {swift_ident(to_camel(name))}: TimeInterval = {float(ms) / 1000.0:.3f}"
            )
    lines.append("        }")
    lines.append("")
    lines.append("        enum Spring {")
    for name, spec in tokens["motion"]["spring"].items():
        bezier = spec.get("bezier")
        bezier_literal = (
            f"({bezier[0]}, {bezier[1]}, {bezier[2]}, {bezier[3]})" if bezier else "nil"
        )
        lines.append(
            f"            static let {swift_ident(to_camel(name))} = SpringSpec("
            f"response: {float(spec['response']):.2f}, "
            f"damping: {float(spec['damping']):.2f}, "
            f"backAmplitude: {float(spec.get('back_amplitude', 0.0)):.2f}, "
            f"bezier: {bezier_literal})"
        )
    lines.append("        }")
    lines.append("")
    ease_exit = tokens["motion"]["ease_exit"]
    lines.append(
        f"        static let easeExit = (x1: {float(ease_exit[0])}, y1: {float(ease_exit[1])}, "
        f"x2: {float(ease_exit[2])}, y2: {float(ease_exit[3])})"
    )
    lines.append("    }")
    lines.append("}")
    lines.append("")

    # Semantic Icons (macOS SF Symbols)
    lines.append("enum PinClipIcons {")
    for key, mapping in icons.items():
        lines.append(f'    static let {to_camel(key)} = "{swift_escape(mapping["macos"])}"')
    lines.append("}")
    lines.append("")

    # Cross-platform Geometric Vector Icons (shared/icons/vectors.json)
    lines.append("enum PinIconMotionKind: String, Equatable {")
    for m in VALID_ICON_MOTIONS:
        lines.append(f"    case {m}")
    lines.append("}")
    lines.append("")
    lines.append("struct PinVectorIconSpec: Equatable {")
    lines.append("    let id: String")
    lines.append("    let viewBox: CGFloat")
    lines.append("    let strokeWidth: CGFloat")
    lines.append("    let basePaths: [String]")
    lines.append("    let accentPaths: [String]")
    lines.append("    let motion: PinIconMotionKind")
    lines.append("    let filledAccent: Bool")
    lines.append("}")
    lines.append("")
    lines.append("enum PinVectorIcons {")
    for key, spec in vectors.items():
        vb = float(spec.get("view_box", 24))
        sw = float(spec.get("stroke_width", 1.85))
        motion = spec.get("motion", "bounce")
        filled = "true" if spec.get("filled_accent", False) else "false"
        base_lit = ", ".join(f'"{swift_escape(p)}"' for p in spec.get("base", []))
        accent_lit = ", ".join(f'"{swift_escape(p)}"' for p in spec.get("accent", []))
        lines.append(f"    static let {swift_ident(to_camel(key))} = PinVectorIconSpec(")
        lines.append(f'        id: "{swift_escape(key)}",')
        lines.append(f"        viewBox: {vb:g},")
        lines.append(f"        strokeWidth: {sw:g},")
        lines.append(f"        basePaths: [{base_lit}],")
        lines.append(f"        accentPaths: [{accent_lit}],")
        lines.append(f"        motion: .{motion},")
        lines.append(f"        filledAccent: {filled}")
        lines.append("    )")
    lines.append("}")
    lines.append("")

    # Plugin Templates
    lines.append("enum SharedPluginTemplates {")
    lines.append("    static let presets: [PluginTemplateItem] = [")
    for tpl in templates:
        pretty_spec = json.dumps(tpl["spec"], ensure_ascii=False, indent=2)
        lines.append("        PluginTemplateItem(")
        lines.append(f'            id: "{swift_escape(tpl["id"])}",')
        lines.append(f'            name: "{swift_escape(tpl["name"])}",')
        lines.append(f'            description: "{swift_escape(tpl["description"])}",')
        lines.append(f'            specJson: "{swift_escape(pretty_spec)}"')
        lines.append("        ),")
    lines.append("    ]")
    lines.append("}")
    lines.append("")

    # Reserved Animations Registry
    lines.append("enum PinClipAnimations {")
    if animations:
        for anim in animations:
            lines.append(f'    static let {to_camel(anim.replace("-", "_"))} = "{swift_escape(anim)}"')
    else:
        lines.append("    static let all: [String] = []")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


# ---------------------------------------------------------------------------
# C#
# ---------------------------------------------------------------------------


def brush_entries(tokens: dict[str, Any], mode: str) -> list[tuple[str, str]]:
    """Legacy brush keys first (migration period), then new semantic keys.

    A legacy key can be byte-identical to the key derived from the semantic
    token it points at (e.g. legacy "PinSurfaceSolidBrush" -> "surface.solid" ->
    "PinSurfaceSolidBrush"). Emitting both writes the same x:Key twice, which
    makes WPF throw "Item has already been added" while parsing
    ThemeBrushes.xaml, so duplicates are collapsed into a single entry.
    """
    theme = tokens["theme"][mode]
    entries: list[tuple[str, str]] = []
    seen: dict[str, str] = {}
    for legacy_key, semantic_key in tokens.get("windows_legacy_map", {}).items():
        value = theme[semantic_key]
        if legacy_key in seen:
            if seen[legacy_key] != value:
                raise ValueError(
                    f"conflicting values for brush key '{legacy_key}': "
                    f"{seen[legacy_key]} vs {value}"
                )
            continue
        seen[legacy_key] = value
        entries.append((legacy_key, value))
    for dotted, hex_val in theme.items():
        brush_key = semantic_brush_key(dotted)
        if brush_key in seen:
            if seen[brush_key] != hex_val:
                raise ValueError(
                    f"conflicting values for brush key '{brush_key}': "
                    f"{seen[brush_key]} vs {hex_val}"
                )
            continue
        seen[brush_key] = hex_val
        entries.append((brush_key, hex_val))
    return entries


def generate_csharp(
    version: str,
    zh: dict[str, str],
    en: dict[str, str],
    tokens: dict[str, Any],
    icons: dict[str, dict[str, str]],
    vectors: dict[str, dict[str, Any]],
    templates: list[dict[str, Any]],
    animations: list[str],
) -> str:
    lines: list[str] = [
        "// AUTO-GENERATED BY shared/gen-resources.py — DO NOT EDIT DIRECTLY.",
        "// Source of truth: VERSION, shared/i18n, shared/design, shared/icons, shared/animations",
        "",
        "using MediaColor = System.Windows.Media.Color;",
        "using PinClip.Windows.Core;",
        "using PinClip.Windows.Platform;",
        "",
        "namespace PinClip.Windows.Generated;",
        "",
        "public static class AppInfo",
        "{",
        f'    public const string Version = "{csharp_escape(version)}";',
        f'    public const string DisplayVersion = "v{csharp_escape(version)}";',
        f'    public const string RepoUrl = "{csharp_escape(REPO_URL)}";',
        "}",
        "",
        "public static class L10n",
        "{",
    ]
    for key in zh:
        z = csharp_escape(zh[key])
        e = csharp_escape(en[key])
        lines.append(f'    public static string {to_pascal(key)} => I18n.T("{z}", "{e}");')
    lines.append("}")
    lines.append("")

    lines.append("public static class DesignTokens")
    lines.append("{")
    lines.append("    public static readonly MediaColor[] AnnotationPalette =")
    lines.append("    [")
    for entry in tokens["annotation_palette"]:
        lines.append(f'        {csharp_color(entry["hex"])}, // {entry["name"]}')
    lines.append("    ];")
    lines.append("")

    lines.append("    public static class PasteStack")
    lines.append("    {")
    for name, value in tokens["paste_stack"].items():
        lines.append(f"        public const double {to_pascal(name)} = {value};")
    lines.append("    }")
    lines.append("")

    beautify = tokens["capture_beautify"]
    lines.append("    public static class CaptureBeautify")
    lines.append("    {")
    lines.append("        public sealed record Style(")
    lines.append("            (double Location, MediaColor Color)[] Gradient, MediaColor Veil, MediaColor Border, MediaColor Shadow);")
    lines.append("")
    for name, value in beautify["metrics"].items():
        kind = "int" if name == "shadow_layers" else "double"
        lines.append(f"        public const {kind} {to_pascal(name)} = {value};")
    lines.append(f'        public static readonly MediaColor CardFill = {csharp_color(beautify["card_fill"])};')
    for name, style in beautify["presets"].items():
        lines.append(f"        public static readonly Style {to_pascal(name)} = new(")
        lines.append("            [")
        for location, color in beautify_gradient(style, tokens):
            lines.append(f"                ({location}, {csharp_color(color)}),")
        lines.append("            ],")
        lines.append(f'            {csharp_color(style["veil"])}, {csharp_color(style["border"])}, {csharp_color(style["shadow"])});')
    lines.append("    }")
    lines.append("")

    for mode_key, prop_name in [("dark", "DarkBrushes"), ("light", "LightBrushes")]:
        lines.append(f"    public static readonly (string Key, MediaColor Color)[] {prop_name} =")
        lines.append("    [")
        for brush_key, hex_val in brush_entries(tokens, mode_key):
            lines.append(f'        ("{csharp_escape(brush_key)}", {csharp_color(hex_val)}),')
        lines.append("    ];")
        lines.append("")

    aurora = tokens["brand"]["aurora"]
    glow_opacity = tokens["brand"]["glow_opacity"]
    lines.append("    public static class Aurora")
    lines.append("    {")
    for stop in ("start", "mid", "end", "glow"):
        entry = aurora[stop]
        lines.append(
            f"        public static readonly MediaColor {to_pascal(stop)}Light = {csharp_color(entry['light'])};"
        )
        lines.append(
            f"        public static readonly MediaColor {to_pascal(stop)}Dark = {csharp_color(entry['dark'])};"
        )
    lines.append(f"        public const double GlowOpacityLight = {float(glow_opacity['light']):.2f};")
    lines.append(f"        public const double GlowOpacityDark = {float(glow_opacity['dark']):.2f};")
    lines.append("    }")
    lines.append("")

    lines.append("    public static class ContentType")
    lines.append("    {")
    for name, hex_val in tokens["content_types"].items():
        lines.append(f"        public static readonly MediaColor {to_pascal(name)} = {csharp_color(hex_val)};")
    lines.append("    }")
    lines.append("")

    lines.append("    public static class Radius")
    lines.append("    {")
    for name, value in tokens["radii"].items():
        lines.append(f"        public const double {to_pascal(name)} = {value};")
    lines.append("    }")
    lines.append("")

    lines.append("    public static class Space")
    lines.append("    {")
    for name, value in tokens["spacing"].items():
        lines.append(f"        public const double S{name} = {value};")
    lines.append("    }")
    lines.append("")

    lines.append("    public static class TypeScale")
    lines.append("    {")
    for name, spec in tokens["type"].items():
        pascal = to_pascal(name)
        lines.append(f"        public const double {pascal}Size = {spec['size']};")
        lines.append(f'        public const string {pascal}Weight = "{csharp_weight(spec["weight"])}";')
        lines.append(f"        public const bool {pascal}IsMono = {str(bool(spec.get('mono'))).lower()};")
    lines.append("    }")
    lines.append("")

    lines.append("    public static class Shadow")
    lines.append("    {")
    for name, spec in tokens["shadow"].items():
        pascal = to_pascal(name)
        lines.append(f"        public const double {pascal}Y = {spec['y']};")
        lines.append(f"        public const double {pascal}Blur = {spec['blur']};")
        lines.append(f"        public const double {pascal}Opacity = {float(spec['opacity']):.2f};")
    lines.append("    }")
    lines.append("")

    lines.append("    public static class Motion")
    lines.append("    {")
    for name, ms in tokens["motion"]["duration"].items():
        if name == "stagger_max":
            lines.append(f"        public const int StaggerMax = {int(ms)};")
        else:
            lines.append(f"        public const double {to_pascal(name)}Ms = {ms};")
    lines.append("")
    lines.append("        public static class Spring")
    lines.append("        {")
    for name, spec in tokens["motion"]["spring"].items():
        pascal = to_pascal(name)
        lines.append(f"            public const double {pascal}Response = {float(spec['response']):.2f};")
        lines.append(f"            public const double {pascal}Damping = {float(spec['damping']):.2f};")
        lines.append(
            f"            public const double {pascal}BackAmplitude = {float(spec.get('back_amplitude', 0.0)):.2f};"
        )
        bezier = spec.get("bezier")
        if bezier:
            joined = ", ".join(f"{float(v):.2f}" for v in bezier)
            lines.append(f"            public static readonly double[] {pascal}Bezier = [{joined}];")
    lines.append("        }")
    lines.append("")
    ease_exit = tokens["motion"]["ease_exit"]
    joined = ", ".join(f"{float(v):.2f}" for v in ease_exit)
    lines.append(f"        public static readonly double[] EaseExit = [{joined}];")
    lines.append("    }")
    lines.append("}")
    lines.append("")

    lines.append("public static class PinClipIcons")
    lines.append("{")
    for key, mapping in icons.items():
        lines.append(f'    public const string {to_pascal(key)} = "{csharp_escape(mapping["windows"])}";')
    lines.append("}")
    lines.append("")

    lines.append("public enum PinIconMotionKind")
    lines.append("{")
    for m in VALID_ICON_MOTIONS:
        pascal_m = m[0].upper() + m[1:]
        lines.append(f"    {pascal_m},")
    lines.append("}")
    lines.append("")
    lines.append("public sealed record PinVectorIconSpec(")
    lines.append("    string Id,")
    lines.append("    double ViewBox,")
    lines.append("    double StrokeWidth,")
    lines.append("    string BasePath,")
    lines.append("    string AccentPath,")
    lines.append("    PinIconMotionKind Motion,")
    lines.append("    bool FilledAccent = false")
    lines.append(");")
    lines.append("")
    lines.append("public static class PinVectorIcons")
    lines.append("{")
    for key, spec in vectors.items():
        vb = float(spec.get("view_box", 24))
        sw = float(spec.get("stroke_width", 1.85))
        motion = spec.get("motion", "bounce")
        pascal_m = motion[0].upper() + motion[1:]
        filled = "true" if spec.get("filled_accent", False) else "false"
        base_joined = " ".join(spec.get("base", []))
        accent_joined = " ".join(spec.get("accent", []))
        lines.append(f"    public static readonly PinVectorIconSpec {to_pascal(key)} = new(")
        lines.append(f'        "{csharp_escape(key)}", {vb:g}, {sw:g},')
        lines.append(f'        "{csharp_escape(base_joined)}",')
        lines.append(f'        "{csharp_escape(accent_joined)}",')
        lines.append(f"        PinIconMotionKind.{pascal_m}, {filled}")
        lines.append("    );")
    lines.append("")
    lines.append("    private static readonly Dictionary<string, PinVectorIconSpec> Lookup = new(StringComparer.OrdinalIgnoreCase)")
    lines.append("    {")
    for key in vectors:
        lines.append(f'        ["{csharp_escape(key)}"] = {to_pascal(key)},')
    lines.append("    };")
    lines.append("")
    lines.append("    public static PinVectorIconSpec? ByName(string? name) =>")
    lines.append("        string.IsNullOrWhiteSpace(name) ? null : (Lookup.TryGetValue(name.Trim(), out var spec) ? spec : null);")
    lines.append("}")
    lines.append("")

    lines.append("public static class SharedPluginTemplates")
    lines.append("{")
    lines.append("    public static readonly IReadOnlyList<PluginTemplateItem> Presets =")
    lines.append("    [")
    for tpl in templates:
        pretty_spec = json.dumps(tpl["spec"], ensure_ascii=False, indent=2)
        lines.append("        new(")
        lines.append(f'            "{csharp_escape(tpl["name"])}",')
        lines.append(f'            "{csharp_escape(tpl["description"])}",')
        lines.append(f'            "{csharp_escape(pretty_spec)}"')
        lines.append("        ),")
    lines.append("    ];")
    lines.append("}")
    lines.append("")

    lines.append("public static class PinClipAnimations")
    lines.append("{")
    if animations:
        for anim in animations:
            lines.append(f'    public const string {to_pascal(anim.replace("-", "_"))} = "{csharp_escape(anim)}";')
    else:
        lines.append("    public static readonly string[] All = [];")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


# ---------------------------------------------------------------------------
# WPF ResourceDictionary
# ---------------------------------------------------------------------------


def generate_theme_xaml(tokens: dict[str, Any]) -> str:
    lines: list[str] = [
        "<!-- AUTO-GENERATED BY shared/gen-resources.py — DO NOT EDIT DIRECTLY. -->",
        "<!-- Source of truth: shared/design/tokens.json (theme.light defaults; ThemeService overrides at runtime). -->",
        '<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"',
        '                    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">',
        "",
    ]
    for brush_key, hex_val in brush_entries(tokens, "light"):
        lines.append(f'    <SolidColorBrush x:Key="{brush_key}" Color="{xaml_color(hex_val)}" />')
    lines.append("")
    lines.append("</ResourceDictionary>")
    lines.append("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------




def _format_timespan(ms: float) -> str:
    """Format milliseconds as a XAML TimeSpan literal (h:mm:ss.fff)."""
    total = int(round(ms))
    hours = total // 3_600_000
    minutes = (total % 3_600_000) // 60_000
    seconds = (total % 60_000) / 1000.0
    return f"{hours}:{minutes:02d}:{seconds:06.3f}"


def generate_tokens_xaml(tokens: dict[str, Any]) -> str:
    """Design-token resources for WPF derived from tokens.json.

    Emits motion durations / easings plus radii, spacing and type sizes so that
    XAML storyboards and styles never hardcode those values
    (AGENTS.md: all motion / spacing / radius values come from tokens.json).
    """
    motion = tokens.get("motion", {})
    durations = motion.get("duration", {})
    springs = motion.get("spring", {})
    ease_exit = motion.get("ease_exit", [0.4, 0.0, 1.0, 1.0])
    radii = tokens.get("radii", {})
    spacing = tokens.get("spacing", {})
    type_scale = tokens.get("type", {})

    lines: list[str] = [
        "<!-- AUTO-GENERATED BY shared/gen-resources.py — DO NOT EDIT DIRECTLY. -->",
        "<!-- Source of truth: shared/design/tokens.json (motion.*, radii, spacing, type) -->",
        "",
        '<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"',
        '                    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"',
        '                    xmlns:sys="clr-namespace:System;assembly=System.Runtime"',
        '                    xmlns:platform="clr-namespace:PinClip.Windows.Platform"',
        '                    xmlns:windows="clr-namespace:System.Windows;assembly=PresentationFramework">',
        "",
        "    <!-- Durations (tokens.json -> motion.duration) -->",
    ]

    for key in ("instant", "fast", "normal", "slow", "signature", "skeleton"):
        ms = durations.get(key)
        if ms is None:
            continue
        name = to_pascal(key)
        lines.append(f'    <Duration x:Key="PinMotion{name}">{_format_timespan(ms)}</Duration>')

    stagger = durations.get("stagger")
    if stagger is not None:
        lines.append(f'    <sys:TimeSpan x:Key="PinMotionStagger">{_format_timespan(stagger)}</sys:TimeSpan>')

    stagger_max = durations.get("stagger_max")
    if stagger_max is not None:
        lines.append(f'    <sys:Int32 x:Key="PinMotionStaggerMax">{int(stagger_max)}</sys:Int32>')

    lines.append("")
    lines.append("    <!-- Easings (tokens.json -> motion.spring / motion.ease_exit) -->")

    for name in ("snappy", "gentle"):
        bezier = springs.get(name, {}).get("bezier")
        if not bezier:
            continue
        lines.append(
            f'    <platform:CubicBezierEasingFunction x:Key="PinEase{name.capitalize()}" '
            f'X1="{bezier[0]}" Y1="{bezier[1]}" X2="{bezier[2]}" Y2="{bezier[3]}" />'
        )

    lines.append(
        f'    <platform:CubicBezierEasingFunction x:Key="PinEaseExit" '
        f'X1="{ease_exit[0]}" Y1="{ease_exit[1]}" X2="{ease_exit[2]}" Y2="{ease_exit[3]}" />'
    )

    bouncy = springs.get("bouncy", {})
    if bouncy:
        lines.append(
            f'    <platform:SpringEasingFunction x:Key="PinEaseBouncy" '
            f'Response="{bouncy.get("response")}" Damping="{bouncy.get("damping")}" '
            f'BackAmplitude="{bouncy.get("back_amplitude")}" />'
        )

    lines.append("")
    lines.append("    <!-- Radii (tokens.json -> radii) -->")
    for key, value in radii.items():
        lines.append(
            f'    <windows:CornerRadius x:Key="PinRadius{to_pascal(key)}">{value}</windows:CornerRadius>'
        )

    lines.append("")
    lines.append("    <!-- Spacing (tokens.json -> spacing) -->")
    for key, value in spacing.items():
        lines.append(f'    <sys:Double x:Key="PinSpace{key}">{value}</sys:Double>')
        lines.append(
            f'    <windows:Thickness x:Key="PinSpace{key}Thickness">{value}</windows:Thickness>'
        )

    lines.append("")
    lines.append("    <!-- Shadow metrics -->")
    for key, spec in tokens["shadow"].items():
        for metric in ("blur", "y", "opacity"):
            name = f"PinShadow{to_pascal(key)}{to_pascal(metric)}"
            lines.append(f'    <sys:Double x:Key="{name}">{spec[metric]}</sys:Double>')

    lines.append("")
    lines.append("    <!-- Type scale (tokens.json -> type) -->")
    for key, spec in type_scale.items():
        if not isinstance(spec, dict):
            continue
        size = spec.get("size")
        if size is None:
            continue
        lines.append(f'    <sys:Double x:Key="PinType{key.capitalize()}Size">{size}</sys:Double>')

    lines.append("")
    lines.append("</ResourceDictionary>")
    lines.append("")

    return "\n".join(lines)

def write_if_changed(path: pathlib.Path, content: str) -> bool:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() and path.read_text(encoding="utf-8") == content:
        return False
    path.write_text(content, encoding="utf-8")
    return True


def is_stale(path: pathlib.Path, content: str) -> bool:
    if not path.exists():
        return True
    return path.read_text(encoding="utf-8") != content


def main() -> int:
    check_only = "--check" in sys.argv[1:]

    try:
        version = load_version()
        cargo_toml_content = sync_workspace_cargo_toml(version)
    except Exception as exc:
        print(f"[gen-resources] version error: {exc}", file=sys.stderr)
        return 1

    zh = load_json("i18n/zh-CN.json")
    en = load_json("i18n/en.json")

    zh_keys = set(zh.keys())
    en_keys = set(en.keys())
    if zh_keys != en_keys:
        missing_en = sorted(zh_keys - en_keys)
        missing_zh = sorted(en_keys - zh_keys)
        print(f"i18n key mismatch! missing in en: {missing_en}, missing in zh-CN: {missing_zh}", file=sys.stderr)
        return 1

    tokens = load_json("design/tokens.json")
    token_errors = validate_tokens(tokens)
    if token_errors:
        for err in token_errors:
            print(f"[gen-resources] token error: {err}", file=sys.stderr)
        return 1

    icons = load_json("icons/icons.json")
    vectors = load_json("icons/vectors.json")
    vector_errors = validate_vectors(vectors)
    if vector_errors:
        for err in vector_errors:
            print(f"[gen-resources] vector icon error: {err}", file=sys.stderr)
        return 1
    templates = load_json("design/plugin_templates.json")
    animations = scan_animations()

    outputs = [
        (CARGO_TOML, cargo_toml_content, "Cargo.toml"),
        (SWIFT_OUT, generate_swift(version, zh, en, tokens, icons, vectors, templates, animations), "Swift"),
        (CSHARP_OUT, generate_csharp(version, zh, en, tokens, icons, vectors, templates, animations), "C#"),
        (XAML_OUT, generate_theme_xaml(tokens), "ThemeBrushes.xaml"),
        (TOKENS_XAML_OUT, generate_tokens_xaml(tokens), "Tokens.xaml"),
    ]

    if check_only:
        stale = [label for path, content, label in outputs if is_stale(path, content)]
        if stale:
            print(f"[gen-resources] stale outputs: {', '.join(stale)} — run python3 shared/gen-resources.py", file=sys.stderr)
            return 1
        print(f"[gen-resources] check OK — v{version}, all generated files up-to-date")
        return 0

    changed = []
    for path, content, label in outputs:
        if write_if_changed(path, content):
            changed.append(label)

    status = ", ".join(
        f"{label}: {'updated' if label in changed else 'up-to-date'}" for _, _, label in outputs
    )
    print(
        f"[gen-resources] v{version} | {status} "
        f"({len(zh)} strings, {len(icons)} icons, {len(templates)} templates, "
        f"{len(tokens['theme']['light'])} theme tokens)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
