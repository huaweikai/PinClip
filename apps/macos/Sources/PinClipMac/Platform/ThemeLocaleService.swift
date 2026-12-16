import AppKit
import Foundation

/// Centralizes macOS appearance (`NSApp.appearance`) and zh-CN / en UI copy resolution.
final class ThemeLocaleService: ObservableObject {
    @Published private(set) var resolvedLocale: String = "zh-CN"
    @Published private(set) var theme: String = "auto"

    var isChinese: Bool { resolvedLocale.hasPrefix("zh") }

    func apply(settings: AppSettingsSnapshot) {
        resolvedLocale = settings.resolved_locale
        theme = settings.theme
        applyAppearance(settings.theme)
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
