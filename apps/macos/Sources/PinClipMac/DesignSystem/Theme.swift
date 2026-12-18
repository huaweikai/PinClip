import AppKit
import SwiftUI

/// Light / dark pair for one semantic design token.
/// Values are generated from `shared/design/tokens.json` (see `DesignTokens.Theme`).
struct ThemeColor {
    let light: NSColor
    let dark: NSColor

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// Appearance-following color. Safe to store; resolves per draw.
    var dynamic: NSColor {
        NSColor(name: nil) { appearance in
            ThemeColor.isDark(appearance) ? dark : light
        }
    }

    var color: Color { Color(nsColor: dynamic) }

    /// Resolved against the *current drawing appearance*.
    /// Use inside `performAsCurrentDrawingAppearance { }` when assigning to CALayer properties.
    var current: NSColor {
        ThemeColor.isDark(NSAppearance.currentDrawing()) ? dark : light
    }

    var currentCGColor: CGColor { current.cgColor }

    func resolved(isDark: Bool) -> NSColor { isDark ? dark : light }

    func cgColor(isDark: Bool) -> CGColor { resolved(isDark: isDark).cgColor }

    func alpha(_ value: CGFloat) -> NSColor { current.withAlphaComponent(value) }
}

// MARK: - Brand Aurora

extension DesignTokens.Aurora {
    static func gradientCGColors(isDark: Bool) -> [CGColor] {
        [
            start.cgColor(isDark: isDark),
            mid.cgColor(isDark: isDark),
            end.cgColor(isDark: isDark)
        ]
    }

    static func glowCGColor(isDark: Bool) -> CGColor {
        glow.cgColor(isDark: isDark)
    }

    static func glowOpacity(isDark: Bool) -> CGFloat {
        isDark ? glowOpacityDark : glowOpacityLight
    }

    static var swiftUIGradient: LinearGradient {
        LinearGradient(
            colors: [start.color, mid.color, end.color],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    static var swiftUIDiagonalGradient: LinearGradient {
        LinearGradient(
            colors: [start.color, mid.color, end.color],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - Specs referenced by generated tokens

/// Type scale entry (`DesignTokens.TypeScale`).
struct TypeSpec {
    let size: CGFloat
    let weight: NSFont.Weight
    var mono: Bool = false

    var font: NSFont {
        mono
            ? .monospacedSystemFont(ofSize: size, weight: weight)
            : .systemFont(ofSize: size, weight: weight)
    }

    var swiftUIFont: Font {
        let swiftUIWeight: Font.Weight
        switch weight {
        case .semibold: swiftUIWeight = .semibold
        case .medium: swiftUIWeight = .medium
        case .bold: swiftUIWeight = .bold
        default: swiftUIWeight = .regular
        }
        return mono
            ? .system(size: size, weight: swiftUIWeight, design: .monospaced)
            : .system(size: size, weight: swiftUIWeight)
    }
}

/// Shadow preset (`DesignTokens.Shadow`).
/// Per AGENTS.md shadows are window / floating-level only, and MUST set `shadowPath`.
struct ShadowSpec {
    let y: CGFloat
    let blur: CGFloat
    let opacity: CGFloat

    func apply(to layer: CALayer, path: CGPath, color: NSColor = .black) {
        layer.shadowColor = color.cgColor
        layer.shadowOpacity = Float(opacity)
        layer.shadowRadius = blur / 2
        // CALayer geometry is y-up, so a downward shadow uses a negative offset.
        layer.shadowOffset = CGSize(width: 0, height: -y)
        layer.shadowPath = path
    }

    static func roundedPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

/// Spring preset (`DesignTokens.Motion.Spring`).
struct SpringSpec {
    let response: Double
    let damping: Double
    let backAmplitude: Double
    let bezier: (CGFloat, CGFloat, CGFloat, CGFloat)?
}
