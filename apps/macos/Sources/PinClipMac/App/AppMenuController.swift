import AppKit
import QuartzCore

/// Value-only status summary provided to `AppMenuController` so menu rendering never inspects
/// window dictionaries or full paste queues.
struct AppMenuSummary: Equatable {
    let shortcuts: ShortcutConfig
    let totalPins: Int
    let clickThroughPinCount: Int
    let arePinsHidden: Bool
    let pasteStackActive: Bool
    let pasteStackCount: Int
    let hasLastCaptureRegion: Bool
}

struct AppMenuActions {
    let onClipboard: () -> Void
    let onTogglePasteStack: () -> Void
    let onUnlockPinPassthrough: () -> Void
    let onToggleAllPins: () -> Void
    let onPinClipboard: () -> Void
    let onTranslate: () -> Void
    let onScreenshotTranslate: () -> Void
    let onScreenshotOcr: () -> Void
    let onScreenshotPin: () -> Void
    let onRepeatLastCapture: () -> Void
    let onDelayCapture3s: () -> Void
    let onDelayCapture5s: () -> Void
    let onSettings: () -> Void
    let onAbout: () -> Void
    let onQuit: () -> Void
}

/// Owns the macOS main menu (standard Edit/Window shortcuts) and status bar item/menu.
final class AppMenuController: NSObject {
    private let themeLocale: ThemeLocaleService
    private let actions: AppMenuActions
    private var statusItem: NSStatusItem?

    init(themeLocale: ThemeLocaleService, actions: AppMenuActions) {
        self.themeLocale = themeLocale
        self.actions = actions
        super.init()
    }

    func setupMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "PinClip")
        let aboutItem = NSMenuItem(title: themeLocale.str(L10n.Menu.about), action: #selector(menuAbout), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings", action: #selector(menuSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit Menu (enables ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z inside TextFields & TextEditors)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window Menu (enables ⌘W close & ⌘M minimize across all NSWindow & FloatingPanel windows)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func setupStatusBar() {
        #if DEBUG
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        #else
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        #endif
        if let button = item.button {
            let icon = PinVectorIconRenderer.menuBarTemplateImage(pointSize: 18)
            icon.accessibilityDescription = "PinClip"
            button.image = icon
            #if DEBUG
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(
                string: "DEV",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                    .foregroundColor: NSColor.labelColor
                ]
            )
            button.toolTip = "PinClip Debug (com.pinclip.app.debug)"
            #endif
        }
        statusItem = item
    }

    func refreshStatusMenu(summary: AppMenuSummary) {
        guard let statusItem else { return }
        let sc = summary.shortcuts
        let clipKey = HotKeyManager.formatDisplay(sc.clipboard)
        let transKey = HotKeyManager.formatDisplay(sc.translate)
        let shotPinKey = HotKeyManager.formatDisplay(sc.screenshot)
        let pinClipKey = HotKeyManager.formatDisplay(sc.pin_clipboard)

        let menu = NSMenu()
        var addedPinBanner = false
        if summary.clickThroughPinCount > 0 {
            let unlockTitle = "\(themeLocale.str(L10n.Menu.unlockPinPassthrough)) (\(summary.clickThroughPinCount))"
            menu.addItem(withTitle: unlockTitle, action: #selector(menuUnlockPinPassthrough), keyEquivalent: "")
            addedPinBanner = true
        }
        if summary.totalPins > 0 {
            let toggleTitle = summary.arePinsHidden
                ? "\(themeLocale.str(L10n.Menu.showAllPins)) (\(summary.totalPins))"
                : "\(themeLocale.str(L10n.Menu.hideAllPins)) (\(summary.totalPins))"
            menu.addItem(withTitle: toggleTitle, action: #selector(menuToggleAllPins), keyEquivalent: "")
            addedPinBanner = true
        }
        if addedPinBanner {
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.clipboard)) (\(clipKey))", action: #selector(menuClipboard), keyEquivalent: "")
        if summary.pasteStackActive {
            menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.pasteStackStop)) (\(summary.pasteStackCount))", action: #selector(menuTogglePasteStack), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: themeLocale.str(L10n.Menu.pasteStack), action: #selector(menuTogglePasteStack), keyEquivalent: "")
        }
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.translate)) (\(transKey))", action: #selector(menuTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.screenshotPin)) (\(shotPinKey))", action: #selector(menuScreenshotPin), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.pinClipboard)) (\(pinClipKey))", action: #selector(menuPinClipboard), keyEquivalent: "")
        if summary.hasLastCaptureRegion {
            menu.addItem(withTitle: themeLocale.str(L10n.Menu.repeatLastCapture), action: #selector(menuRepeatLastCapture), keyEquivalent: "")
        }
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.delayCapture3s), action: #selector(menuDelayCapture3s), keyEquivalent: "")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.delayCapture5s), action: #selector(menuDelayCapture5s), keyEquivalent: "")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.screenshotTranslate), action: #selector(menuScreenshotTranslate), keyEquivalent: "")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.screenshotOcr), action: #selector(menuScreenshotOcr), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.settings), action: #selector(menuSettings), keyEquivalent: ",")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.about), action: #selector(menuAbout), keyEquivalent: "")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.quit), action: #selector(menuQuit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    /// Subtle 1-beat nod animation on the menu bar icon when a new clipboard item is captured.
    func nodStatusBarIcon() {
        guard PinMotion.allowsTransform, let button = statusItem?.button else { return }
        button.wantsLayer = true
        guard let layer = button.layer else { return }

        let anim = CAKeyframeAnimation(keyPath: "transform.translation.y")
        anim.values = [0, -2.5, 0.8, 0]
        anim.keyTimes = [0, 0.35, 0.72, 1.0]
        anim.duration = DesignTokens.Motion.Duration.normal
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(anim, forKey: "statusbar.nod")
    }

    @objc private func menuClipboard() { actions.onClipboard() }
    @objc private func menuTogglePasteStack() { actions.onTogglePasteStack() }
    @objc private func menuUnlockPinPassthrough() { actions.onUnlockPinPassthrough() }
    @objc private func menuToggleAllPins() { actions.onToggleAllPins() }
    @objc private func menuPinClipboard() { actions.onPinClipboard() }
    @objc private func menuTranslate() { actions.onTranslate() }
    @objc private func menuScreenshotTranslate() { actions.onScreenshotTranslate() }
    @objc private func menuScreenshotOcr() { actions.onScreenshotOcr() }
    @objc private func menuScreenshotPin() { actions.onScreenshotPin() }
    @objc private func menuRepeatLastCapture() { actions.onRepeatLastCapture() }
    @objc private func menuDelayCapture3s() { actions.onDelayCapture3s() }
    @objc private func menuDelayCapture5s() { actions.onDelayCapture5s() }
    @objc private func menuSettings() { actions.onSettings() }
    @objc private func menuAbout() { actions.onAbout() }
    @objc private func menuQuit() { actions.onQuit() }
}
