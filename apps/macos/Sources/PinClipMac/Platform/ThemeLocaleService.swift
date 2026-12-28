import AppKit
import Foundation

/// Centralizes macOS appearance (`NSApp.appearance`), zh-CN / en UI copy resolution,
/// and live Vivid Glass motion / Pin glow preferences.
final class ThemeLocaleService: ObservableObject {
    @Published private(set) var resolvedLocale: String = "zh-CN"
    @Published private(set) var theme: String = "auto"
    @Published private(set) var motionLevel: PinMotion.Level = .full
    @Published private(set) var pinFocusGlow: Bool = true
    @Published private(set) var privacyRedactAvatars: Bool = true

    var isChinese: Bool { resolvedLocale.hasPrefix("zh") }

    func apply(settings: AppSettingsSnapshot) {
        resolvedLocale = settings.resolved_locale
        theme = settings.theme
        applyAppearance(settings.theme)
        applyMotionLevel(settings.resolvedMotionLevel)
        applyPinFocusGlow(settings.resolvedPinFocusGlow)
        applyPrivacyRedactAvatars(settings.resolvedPrivacyRedactAvatars)
    }

    func applyMotionLevel(_ raw: String) {
        let parsed = PinMotion.Level(rawValue: raw.lowercased()) ?? .full
        PinMotion.level = parsed
        if motionLevel != parsed {
            motionLevel = parsed
        }
    }

    func applyPinFocusGlow(_ enabled: Bool) {
        if pinFocusGlow != enabled {
            pinFocusGlow = enabled
        }
    }

    func applyPrivacyRedactAvatars(_ enabled: Bool) {
        if privacyRedactAvatars != enabled {
            privacyRedactAvatars = enabled
        }
    }

    func applyAppearance(_ theme: String) {
        self.theme = theme
        switch theme {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil
        }
    }

    func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    func str(_ entry: L10nText) -> String {
        entry.resolve(isChinese: isChinese)
    }

    static func activateApp() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
