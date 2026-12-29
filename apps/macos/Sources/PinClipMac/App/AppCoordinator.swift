import AppKit
import Carbon
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Central Coordinator owning app services and deterministic window lifecycles.
/// - Clipboard panel: hybrid lifecycle (hides for 0ms re-open; tears down VM + cache after 20s idle)
/// - Translate / Settings / Pin windows: destroyed immediately on close to keep idle RSS minimal.
final class AppCoordinator: NSObject {
    private static let clipboardIdleTeardownSeconds: TimeInterval = 20

    private let singleInstanceGuard = SingleInstanceGuard()
    private var client: PinClipClient!
    private let themeLocale = ThemeLocaleService()
    private var hotKeyManager: HotKeyManager!
    private var statusItem: NSStatusItem!

    // Window controllers managed with deterministic ownership
    private var clipboardController: ClipboardPanelController?
    private var offeredFullDiskAccess = false
    private var translateController: TranslatePanelController?
    private var settingsController: SettingsWindowController?
    private var editorsByPin: [UUID: EditorWindowController] = [:]
    private var screenshotController: ScreenshotOverlayController?
    private var delayCaptureController: DelayCaptureCountdownController?
    private var lastCaptureRegion: (displayID: CGDirectDisplayID, normalizedRect: CGRect)?
    private var recordRegionController: RecordRegionController?
    private var scrollCaptureController: ScrollCaptureController?
    private var pasteStackController: PasteStackHudController?
    private var clipboardAppObserver: NSObjectProtocol?
    private let pasteStackQueue = DispatchQueue(label: "com.pinclip.app.paste-stack", qos: .userInitiated)
    private var pasteStackHasHotkey: Bool = false
    private var pendingScreenshot: UUID?
    private var pinControllers: [UUID: PinPanelController] = [:]
    private var textPinControllers: [UUID: TextPinPanelController] = [:]
    private var clickThroughPinIds: Set<UUID> = []
    private var arePinsHidden = false
    private var memoryTrimWorkItem: DispatchWorkItem?
    private var autoBackupTimer: DispatchSourceTimer?
    private var transientHudPanel: NSPanel?
    private var transientHudDismissWorkItem: DispatchWorkItem?

    func start() {
        URLCache.shared.memoryCapacity = 0
        URLCache.shared.diskCapacity = 0

        do {
            #if DEBUG
            let debugDataDir = Self.resolveDebugDataDir()
            Self.seedDebugShortcutsIfNeeded(dataDir: debugDataDir)
            Self.seedDebugPluginsFromReleaseIfNeeded(dataDir: debugDataDir)
            client = try PinClipClient(dataDir: debugDataDir)
            #else
            client = try PinClipClient()
            #endif
        } catch {
            let alert = NSAlert()
            alert.messageText = "PinClip 启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        if let dataDir = try? client.getDataDir() {
            let acquired = singleInstanceGuard.acquireOrWakeExisting(dataDir: dataDir) { [weak self] in
                self?.openSettings()
            }
            if !acquired {
                NSApp.terminate(nil)
                return
            }
        }

        if let settings = try? client.getAppSettings() {
            themeLocale.apply(settings: settings)
        }

        client.onEvent = { [weak self] event in
            self?.handleCoreEvent(event)
        }

        hotKeyManager = HotKeyManager { [weak self] action in
            self?.handleHotKey(action)
        }
        if let shortcuts = try? client.getShortcuts() {
            _ = hotKeyManager.apply(config: shortcuts)
        }

        setupMainMenu()
        setupStatusBar()
        refreshStatusMenu()
        clipboardAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = app.bundleIdentifier ?? app.localizedName else { return }
            self?.client?.noteClipboardAppDeactivation(
                id: id, name: app.localizedName ?? id, changeCount: NSPasteboard.general.changeCount
            )
        }
        client.startClipboardWatcher()
        startAutoBackupScheduler()

        #if DEBUG
        openSettings()
        #else
        scheduleMemoryTrim(delay: 2.0)
        #endif
    }

    /// Periodic auto-backup tick: first check 60s after launch, then every 30 minutes.
    /// Core decides whether a backup is due (interval, fingerprint change, cooldown).
    private func startAutoBackupScheduler() {
        autoBackupTimer?.cancel()
        guard let clientRef = client else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.pinclip.app.autobackup", qos: .utility))
        timer.schedule(deadline: .now() + 60, repeating: 30 * 60, leeway: .seconds(30))
        timer.setEventHandler {
            _ = try? clientRef.autoBackupTick()
        }
        timer.resume()
        autoBackupTimer = timer
    }

    /// Reclaims transient SQLite page caches and asks Darwin libmalloc to return unused heap
    /// pages to XNU once heavy windows (screenshot, pin, translate, settings, clipboard) close.
    private func scheduleMemoryTrim(delay: TimeInterval = 0.35) {
        memoryTrimWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.memoryTrimWorkItem = nil
            URLCache.shared.removeAllCachedResponses()
            self.client?.trimMemory()
            malloc_zone_pressure_relief(nil, 0)
        }
        memoryTrimWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func shutdown() {
        if let clipboardAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(clipboardAppObserver)
            self.clipboardAppObserver = nil
        }
        pendingScreenshot = nil
        autoBackupTimer?.cancel()
        autoBackupTimer = nil
        memoryTrimWorkItem?.cancel()
        memoryTrimWorkItem = nil
        hotKeyManager?.unregisterAll()
        clipboardController?.teardown()
        clipboardController = nil
        translateController?.closeAndCleanup()
        translateController = nil
        settingsController?.close()
        settingsController = nil
        for editor in Array(editorsByPin.values) {
            editor.closeAndCleanup()
        }
        cancelDelayCapture()
        screenshotController?.closeAndCleanup()
        screenshotController = nil
        recordRegionController?.closeAndCleanup()
        recordRegionController = nil
        scrollCaptureController?.closeAndCleanup(force: true)
        scrollCaptureController = nil
        closePasteStackHud()
        for (_, pin) in pinControllers {
            pin.closeAndCleanup()
        }
        pinControllers.removeAll()
        for (_, textPin) in textPinControllers {
            textPin.closeAndCleanup()
        }
        textPinControllers.removeAll()
        clickThroughPinIds.removeAll()
        ThumbnailCache.shared.clearAll()
        client?.shutdown()
    }

    // MARK: - Core Events

    private func handleCoreEvent(_ event: PinClipCoreEvent) {
        switch event {
        case .clipboardChanged:
            nodStatusBarIcon()
            if clipboardController?.isVisible == true {
                clipboardController?.notifyClipboardChanged()
            } else {
                // Reclaim temporary Rust RGBA/PNG encoder pages after background image copies
                scheduleMemoryTrim(delay: 1.0)
            }
        case .pasteStackChanged:
            syncPasteStackHud()
        case .pluginsChanged:
            translateController?.viewModel.refreshPlugins()
            settingsController?.viewModel.loadAll()
            for pin in pinControllers.values {
                pin.refreshPlugins()
            }
        case .historyChanged:
            settingsController?.viewModel.handleHistoryChanged()
        case .pluginDebugLogChanged:
            settingsController?.viewModel.refreshPluginDebugLogs()
        case .translateStreamUpdated:
            translateController?.viewModel.handleStreamUpdated()
        case .shortcutsChanged:
            if let shortcuts = try? client.getShortcuts() {
                _ = hotKeyManager.apply(config: shortcuts)
            }
            refreshStatusMenu()
        case .languageChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
            pasteStackController?.refreshAppearanceAndLocale()
            refreshStatusMenu()
        case .themeChanged, .motionChanged, .pinGlowChanged, .privacyAvatarsChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
            pasteStackController?.refreshAppearanceAndLocale()
        }
    }

    /// Subtle 1-beat nod animation on the menu bar icon when a new clipboard item is captured.
    private func nodStatusBarIcon() {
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

    // MARK: - Main Menu (Enables standard macOS ⌘W / ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z / ⌘Q routing)

    private func setupMainMenu() {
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

        // Edit Menu (fixes ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z inside TextFields & TextEditors)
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

    #if DEBUG
    private static func resolveDebugDataDir() -> String {
        let bundleId = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = (bundleId?.isEmpty == false && bundleId != "com.pinclip.app")
            ? bundleId!
            : "com.pinclip.app.debug"
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent(folderName, isDirectory: true).path
    }

    /// Seeds non-conflicting default hotkeys (⌃⌥V / ⌃⌥A / ⌃⌥T) on first Debug launch
    /// so Debug and Release instances can run side-by-side without Carbon hotkey collisions.
    private static func seedDebugShortcutsIfNeeded(dataDir: String) {
        let dirURL = URL(fileURLWithPath: dataDir, isDirectory: true)
        let shortcutsURL = dirURL.appendingPathComponent("shortcuts.json")
        guard !FileManager.default.fileExists(atPath: shortcutsURL.path) else { return }
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let defaultDebugJson = """
        {
          "clipboard": "Ctrl+Alt+V",
          "screenshot": "Ctrl+Alt+A",
          "translate": "Ctrl+Alt+T",
          "pin_clipboard": "Ctrl+Alt+P"
        }
        """
        try? defaultDebugJson.write(to: shortcutsURL, atomically: true, encoding: .utf8)
    }

    /// One-time copy of translator plugin configs (`plugin_state.json` + `plugins/*.json`)
    /// from the Release data dir into the isolated Debug data dir before Debug has saved
    /// plugin state, so API keys (e.g. Volcengine / custom LLM plugins) work out of the box
    /// without mutating Release state.
    private static func seedDebugPluginsFromReleaseIfNeeded(dataDir: String) {
        let fm = FileManager.default
        let debugDir = URL(fileURLWithPath: dataDir, isDirectory: true)
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? debugDir.deletingLastPathComponent()
        let releaseDir = appSupport.appendingPathComponent("com.pinclip.app", isDirectory: true)
        guard releaseDir.standardizedFileURL != debugDir.standardizedFileURL else { return }

        let releaseState = releaseDir.appendingPathComponent("plugin_state.json")
        guard fm.fileExists(atPath: releaseState.path) else { return }

        let debugState = debugDir.appendingPathComponent("plugin_state.json")
        guard !fm.fileExists(atPath: debugState.path) else { return }
        try? fm.createDirectory(at: debugDir, withIntermediateDirectories: true)

        // Copy custom plugin JSON specs first
        let releasePluginsDir = releaseDir.appendingPathComponent("plugins", isDirectory: true)
        let debugPluginsDir = debugDir.appendingPathComponent("plugins", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: releasePluginsDir, includingPropertiesForKeys: nil) {
            try? fm.createDirectory(at: debugPluginsDir, withIntermediateDirectories: true)
            for src in entries where src.pathExtension.lowercased() == "json" {
                let dst = debugPluginsDir.appendingPathComponent(src.lastPathComponent)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }

        // Copy plugin_state.json (preserve 0600 permissions)
        try? fm.copyItem(at: releaseState, to: debugState)
    }
    #endif

    // MARK: - Status Bar

    private func setupStatusBar() {
        #if DEBUG
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        #else
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        #endif
        if let button = statusItem.button {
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
    }

    private func refreshStatusMenu() {
        let sc = (try? client.getShortcuts()) ?? ShortcutConfig(
            clipboard: "Alt+V",
            screenshot: "Alt+A",
            translate: "Alt+T",
            pin_clipboard: "Alt+P"
        )
        let clipKey = HotKeyManager.formatDisplay(sc.clipboard)
        let transKey = HotKeyManager.formatDisplay(sc.translate)
        let shotPinKey = HotKeyManager.formatDisplay(sc.screenshot)
        let pinClipKey = HotKeyManager.formatDisplay(sc.pin_clipboard)

        let menu = NSMenu()
        let totalPins = pinControllers.count + textPinControllers.count
        var addedPinBanner = false
        if !clickThroughPinIds.isEmpty {
            let unlockTitle = "\(themeLocale.str(L10n.Menu.unlockPinPassthrough)) (\(clickThroughPinIds.count))"
            menu.addItem(withTitle: unlockTitle, action: #selector(menuUnlockPinPassthrough), keyEquivalent: "")
            addedPinBanner = true
        }
        if totalPins > 0 {
            let toggleTitle = arePinsHidden
                ? "\(themeLocale.str(L10n.Menu.showAllPins)) (\(totalPins))"
                : "\(themeLocale.str(L10n.Menu.hideAllPins)) (\(totalPins))"
            menu.addItem(withTitle: toggleTitle, action: #selector(menuToggleAllPins), keyEquivalent: "")
            addedPinBanner = true
        }
        if addedPinBanner {
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.clipboard)) (\(clipKey))", action: #selector(menuClipboard), keyEquivalent: "")
        if let stack = try? client.pasteStackState(), stack.active {
            menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.pasteStackStop)) (\(stack.count))", action: #selector(menuTogglePasteStack), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: themeLocale.str(L10n.Menu.pasteStack), action: #selector(menuTogglePasteStack), keyEquivalent: "")
        }
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.translate)) (\(transKey))", action: #selector(menuTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.screenshotPin)) (\(shotPinKey))", action: #selector(menuScreenshotPin), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.pinClipboard)) (\(pinClipKey))", action: #selector(menuPinClipboard), keyEquivalent: "")
        if lastCaptureRegion != nil {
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

    @objc private func menuClipboard() { toggleClipboardPanel() }
    @objc private func menuTogglePasteStack() { togglePasteStack() }
    @objc private func menuUnlockPinPassthrough() { unlockAllClickThroughPins() }
    @objc private func menuToggleAllPins() { toggleAllPinsVisibility() }
    @objc private func menuPinClipboard() { pinCurrentClipboard() }
    @objc private func menuTranslate() {
        client.captureFrontmostApp()
        openTranslate(text: "")
    }
    @objc private func menuScreenshotTranslate() { triggerNativeMacScreenshot(mode: .translate) }
    @objc private func menuScreenshotOcr() { triggerNativeMacScreenshot(mode: .silentOcr) }
    @objc private func menuScreenshotPin() { triggerNativeMacScreenshot(mode: .annotate) }
    @objc private func menuRepeatLastCapture() { triggerNativeMacScreenshot(mode: .annotate, useLastRegion: true) }
    @objc private func menuDelayCapture3s() { startDelayCapture(seconds: 3, mode: .annotate) }
    @objc private func menuDelayCapture5s() { startDelayCapture(seconds: 5, mode: .annotate) }
    @objc private func menuSettings() { openSettings() }
    @objc private func menuAbout() { openSettings(section: .about) }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    // MARK: - Actions

    private func handleHotKey(_ action: MacHotKeyAction) {
        switch action {
        case .clipboard:
            toggleClipboardPanel()
        case .translate:
            triggerSelectionTranslate()
        case .screenshotAnnotate:
            triggerNativeMacScreenshot(mode: .annotate)
        case .pinClipboard:
            pinCurrentClipboard()
        case .cancelDelayCapture:
            cancelDelayCapture()
        case .pasteStackNext:
            performPasteStackNext()
        }
    }

    // MARK: - Paste Stack (Sequential Paste Queue)

    private func togglePasteStack() {
        guard let client else { return }
        if let snap = try? client.pasteStackState(), snap.active {
            _ = try? client.pasteStackStop()
        } else {
            _ = try? client.pasteStackStart()
        }
        syncPasteStackHud()
    }

    private func syncPasteStackHud() {
        guard let client, let snap = try? client.pasteStackState() else {
            closePasteStackHud()
            return
        }
        if !snap.active {
            closePasteStackHud()
            refreshStatusMenu()
            return
        }

        if !pasteStackHasHotkey {
            pasteStackHasHotkey = hotKeyManager?.registerPasteStackNext() ?? false
        }

        if let hud = pasteStackController {
            hud.update(snapshot: snap, hasHotkey: pasteStackHasHotkey)
        } else {
            let hud = PasteStackHudController(
                snapshot: snap,
                locale: themeLocale,
                hasHotkey: pasteStackHasHotkey,
                callbacks: PasteStackHudController.Callbacks(
                    onPasteNext: { [weak self] in self?.performPasteStackNext() },
                    onSkip: { [weak self] in _ = try? self?.client?.pasteStackSkip() },
                    onToggleRecording: { [weak self] in
                        guard let self, let current = try? self.client?.pasteStackState() else { return }
                        _ = try? self.client?.pasteStackSetRecording(!current.recording)
                    },
                    onToggleOrder: { [weak self] in
                        guard let self, let current = try? self.client?.pasteStackState() else { return }
                        let nextOrder: PasteStackOrder = current.order == .fifo ? .lifo : .fifo
                        _ = try? self.client?.pasteStackSetOrder(nextOrder)
                    },
                    onClear: { [weak self] in _ = try? self?.client?.pasteStackClear() },
                    onClose: { [weak self] in _ = try? self?.client?.pasteStackStop() }
                )
            )
            pasteStackController = hud
            hud.show()
        }
        refreshStatusMenu()
    }

    private func closePasteStackHud() {
        pasteStackController?.closeAndCleanup()
        pasteStackController = nil
        if pasteStackHasHotkey {
            hotKeyManager?.unregisterPasteStackNext()
            pasteStackHasHotkey = false
        }
    }

    private func performPasteStackNext() {
        guard let clientRef = client else { return }
        pasteStackQueue.async {
            guard let res = try? clientRef.pasteStackPasteNext(autoPaste: true) else { return }
            DispatchQueue.main.async {
                if res.needs_permission {
                    _ = try? clientRef.getPermissions(promptAccessibility: true)
                } else if res.pasted {
                    PinMotion.haptic(.alignment)
                }
            }
        }
    }

    private func toggleAllPinsVisibility() {
        let total = pinControllers.count + textPinControllers.count
        guard total > 0 else {
            arePinsHidden = false
            refreshStatusMenu()
            return
        }
        arePinsHidden.toggle()
        for (_, pin) in pinControllers {
            pin.setHidden(arePinsHidden)
        }
        for (_, textPin) in textPinControllers {
            textPin.setHidden(arePinsHidden)
        }
        refreshStatusMenu()
    }

    private func pinCurrentClipboard() {
        let pb = NSPasteboard.general
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "bmp", "tiff", "tif", "heic"]

        // 1. Check copied file URLs first so Finder file icons (TIFF) don't shadow actual image files
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            if let first = urls.first,
               imageExts.contains(first.pathExtension.lowercased()),
               let nsImg = NSImage(contentsOf: first),
               let pngPath = Self.writeNSImageToTempPNG(nsImg) {
                openPinPanel(imagePath: pngPath, isOwnedTempFile: true)
                return
            }
        } else if let nsImg = NSImage(pasteboard: pb),
                  let pngPath = Self.writeNSImageToTempPNG(nsImg) {
            // 2. Direct image on clipboard (PNG / TIFF / NSImage)
            openPinPanel(imagePath: pngPath, isOwnedTempFile: true)
            return
        }

        // 3. Non-empty text on clipboard -> Text Pin
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let isCode = text.contains("\n") && (text.contains("{") || text.contains("func ") || text.contains("const ") || text.contains("def ") || text.contains("SELECT "))
            openTextPin(text: text, isCode: isCode)
            return
        }

        // 4. Empty clipboard feedback
        let cursor = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main {
            showTransientHud(
                text: themeLocale.str(L10n.Pin.clipboardEmpty),
                symbol: "exclamationmark.circle.fill",
                tint: DesignTokens.Theme.Status.warning.dynamic,
                screenFrame: screen.visibleFrame
            )
        }
    }

    private static func writeNSImageToTempPNG(_ image: NSImage) -> String? {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        let tmpPath = NSTemporaryDirectory()
            + "pinclip_cb_pin_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
        let url = URL(fileURLWithPath: tmpPath)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return tmpPath
    }

    private func toggleClipboardPanel() {
        if let controller = clipboardController, controller.isVisible {
            controller.hide(restoreFocus: true)
            return
        }

        client.captureFrontmostApp()
        if clipboardController == nil {
            clipboardController = ClipboardPanelController(
                client: client,
                locale: themeLocale,
                idleTeardownSeconds: Self.clipboardIdleTeardownSeconds,
                showFilePasteFailure: { [weak self] failure in
                    self?.handleFilePasteFailure(failure)
                },
                onTranslateText: { [weak self] text in
                    self?.openTranslate(text: text)
                },
                onTranslateImage: { [weak self] path in
                    self?.openClipboardImageTranslation(imagePath: path)
                },
                onAnnotateImage: { [weak self] path in
                    self?.openEditorForClipboardImage(imagePath: path)
                },
                onPinText: { [weak self] text, isCode in
                    self?.openTextPin(text: text, isCode: isCode)
                },
                onPinImage: { [weak self] path in
                    self?.openPinPanel(imagePath: path, isOwnedTempFile: true)
                },
                onTeardown: { [weak self] in
                    self?.clipboardController = nil
                    self?.scheduleMemoryTrim()
                }
            )
        }
        clipboardController?.show()
    }

    private func handleFilePasteFailure(_ failure: FilePasteFailure) {
        if case .accessDenied = failure, !offeredFullDiskAccess {
            if let controller = clipboardController, controller.isVisible {
                if controller.hide(restoreFocus: false, afterClose: { [weak self] in
                    self?.showFullDiskAccessRequest()
                }) {
                    return
                }
            } else {
                showFullDiskAccessRequest()
                return
            }
        }

        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main else { return }
        showTransientHud(
            text: themeLocale.str(failure.message),
            symbol: "exclamationmark.triangle.fill",
            tint: DesignTokens.Theme.Status.danger.dynamic,
            screenFrame: screen.visibleFrame
        )
    }

    private func showFullDiskAccessRequest() {
        guard !offeredFullDiskAccess else { return }
        offeredFullDiskAccess = true
        ThemeLocaleService.activateApp()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = themeLocale.str(L10n.Settings.permFullDiskTitle)
        alert.informativeText = themeLocale.str(L10n.Clipboard.fileAccessRequestDesc)
        alert.addButton(withTitle: themeLocale.str(L10n.Settings.permFullDiskOpen))
        alert.addButton(withTitle: themeLocale.str(L10n.Common.cancel)).keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertFirstButtonReturn {
            FullDiskAccess.openSystemSettings()
        } else {
            client?.restorePreviousApp()
        }
    }

    private func triggerSelectionTranslate() {
        client.captureFrontmostApp()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let selected = self?.client.captureSelectedText() ?? ""
            DispatchQueue.main.async {
                self?.openTranslate(text: selected)
            }
        }
    }

    private func openTranslate(text: String) {
        client.captureFrontmostApp()
        let controller = ensureTranslateController()
        controller.show(text: text)
    }

    private func openTranslate(imagePath: String, isOwnedTempFile: Bool) {
        let controller = ensureTranslateController()
        controller.show(imagePath: imagePath, isOwnedTempFile: isOwnedTempFile)
    }

    private func ensureTranslateController() -> TranslatePanelController {
        if let existing = translateController {
            return existing
        }
        let created = TranslatePanelController(
            client: client,
            locale: themeLocale,
            onPinText: { [weak self] text, isCode in
                self?.openTextPin(text: text, isCode: isCode)
            },
            onClose: { [weak self] in
                self?.translateController = nil
                self?.scheduleMemoryTrim()
            }
        )
        translateController = created
        return created
    }

    private func startDelayCapture(seconds: Int, mode: ScreenshotCaptureMode) {
        cancelDelayCapture()
        pendingScreenshot = nil
        if let active = screenshotController {
            active.closeAndCleanup()
            screenshotController = nil
        }

        let perms = try? client.getPermissions(promptAccessibility: false, promptScreen: false)
        if let perms, !perms.screen_recording {
            _ = try? client.getPermissions(promptAccessibility: false, promptScreen: true)
            showScreenRecordingPermissionAlert()
            return
        }

        let countdown = DelayCaptureCountdownController(
            seconds: seconds,
            locale: themeLocale,
            canCancelWithEscape: hotKeyManager.registerDelayCancel(),
            onFire: { [weak self] in
                self?.clearDelayCapture()
                self?.triggerNativeMacScreenshot(mode: mode)
            },
            onCancel: { [weak self] in
                self?.clearDelayCapture()
            }
        )
        delayCaptureController = countdown
        countdown.start()
    }

    private func cancelDelayCapture() {
        delayCaptureController?.cancel()
        clearDelayCapture()
    }

    private func clearDelayCapture() {
        delayCaptureController = nil
        hotKeyManager?.unregisterDelayCancel()
    }

    private func recordLastCaptureRegion(snapshot: FrozenScreenSnapshot, rect: CGRect) {
        let s = rect.standardized
        let size = snapshot.screen.frame.size
        guard s.width >= 8, s.height >= 8, size.width > 0, size.height > 0 else { return }
        let wasNil = (lastCaptureRegion == nil)
        lastCaptureRegion = (snapshot.displayID, CGRect(
            x: s.minX / size.width, y: s.minY / size.height,
            width: s.width / size.width, height: s.height / size.height
        ))
        if wasNil {
            refreshStatusMenu()
        }
    }

    private func resolvedLastRegion(for snapshot: FrozenScreenSnapshot) -> CGRect? {
        guard let saved = lastCaptureRegion, saved.displayID == snapshot.displayID else { return nil }
        let bounds = CGRect(origin: .zero, size: snapshot.screen.frame.size)
        let normalized = saved.normalizedRect
        let rect = CGRect(
            x: normalized.minX * bounds.width, y: normalized.minY * bounds.height,
            width: normalized.width * bounds.width, height: normalized.height * bounds.height
        )
        let clipped = rect.intersection(bounds)
        return (!clipped.isNull && clipped.width >= 8 && clipped.height >= 8) ? clipped : nil
    }

    private func triggerNativeMacScreenshot(mode: ScreenshotCaptureMode, useLastRegion: Bool = false) {
        guard pendingScreenshot == nil else { return }

        if delayCaptureController != nil {
            cancelDelayCapture()
            return
        }

        // Toggle off if overlay is already active
        if let active = screenshotController {
            active.closeAndCleanup()
            screenshotController = nil
            return
        }
        if let rec = recordRegionController {
            guard !rec.isTransitioning else { return }
            rec.closeAndCleanup()
            recordRegionController = nil
            return
        }
        if let scroll = scrollCaptureController {
            if scroll.isExportLocked {
                // Do not interrupt an in-flight finish or pending retry export (UI-05).
                return
            }
            scroll.closeAndCleanup()
            scrollCaptureController = nil
            return
        }

        // Verify Screen Recording permission before freezing via ScreenCaptureKit
        let perms = try? client.getPermissions(promptAccessibility: false, promptScreen: false)
        if let perms, !perms.screen_recording {
            _ = try? client.getPermissions(promptAccessibility: false, promptScreen: true)
            showScreenRecordingPermissionAlert()
            return
        }

        let request = UUID()
        pendingScreenshot = request
        let preferredDisplayID = useLastRegion ? lastCaptureRegion?.displayID : nil
        ScreenFreezeCapture.captureDisplay(preferredDisplayID: preferredDisplayID) { [weak self] snapshot in
            guard let self, self.pendingScreenshot == request else { return }
            self.pendingScreenshot = nil
            guard let snapshot else {
                self.showScreenRecordingPermissionAlert()
                return
            }

            let matchedLast = self.resolvedLastRegion(for: snapshot)
            let controller = ScreenshotOverlayController(
                snapshot: snapshot,
                isChinese: self.themeLocale.isChinese,
                captureMode: mode,
                lastRegion: matchedLast,
                initialSelection: useLastRegion ? matchedLast : nil,
                client: self.client,
                onAction: { [weak self] action in
                    self?.handleScreenshotAction(action, snapshot: snapshot, mode: mode)
                },
                onClose: { [weak self] in
                    self?.screenshotController = nil
                    self?.scheduleMemoryTrim(delay: 0.25)
                }
            )
            self.screenshotController = controller
            controller.show()
        }
    }

    private func handleScreenshotAction(_ action: ScreenshotOverlayAction, snapshot: FrozenScreenSnapshot, mode: ScreenshotCaptureMode) {
        let viewSize = snapshot.screen.frame.size
        let screenFrame = snapshot.screen.frame

        // Tear down frozen overlay immediately so the large CGImage is freed as soon as we finish cropping
        let activeOverlay = screenshotController
        screenshotController = nil
        activeOverlay?.closeAndCleanup()

        switch action {
        case .cancel:
            scheduleMemoryTrim(delay: 0.25)
            return

        case .delayCapture(let seconds):
            startDelayCapture(seconds: seconds, mode: mode)
            return

        case .copyColor(let hex):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(hex, forType: .string)
            scheduleMemoryTrim(delay: 0.25)
            return

        case .copyMeasurement(let text):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            PinMotion.haptic(.generic)
            showTransientHud(
                text: "\(themeLocale.str(L10n.Capture.rulerCopied)): \(text)",
                symbol: "checkmark.circle.fill",
                tint: DesignTokens.Theme.Status.success.dynamic,
                screenFrame: screenFrame
            )
            scheduleMemoryTrim(delay: 0.25)
            return

        case .pin(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify,
                beautifyPreset: payload.beautifyPreset
            ) else { return }
            // Convert flipped top-left local overlay rect into AppKit bottom-left global screen rect for seamless in-place pinning
            let appKitRect = NSRect(
                x: screenFrame.origin.x + payload.rect.minX,
                y: screenFrame.maxY - payload.rect.maxY,
                width: payload.rect.width,
                height: payload.rect.height
            )
            openPinPanel(imagePath: path, isOwnedTempFile: true, anchorScreenRect: appKitRect)

        case .qr(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: [],
                mosaicImage: nil,
                beautify: false
            ) else { return }
            guard let clientRef = client else { return }
            let targetScreenFrame = screenFrame
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    try? FileManager.default.removeItem(atPath: path)
                }
                do {
                    let payloads = try clientRef.detectQrInImageFile(path)
                    let joined = payloads.joined(separator: "\n")
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if joined.isEmpty {
                            self.showTransientHud(
                                text: self.themeLocale.str(L10n.Capture.qrEmpty),
                                symbol: "exclamationmark.circle.fill",
                                tint: DesignTokens.Theme.Status.warning.dynamic,
                                screenFrame: targetScreenFrame
                            )
                        } else {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(joined, forType: .string)
                            PinMotion.haptic(.levelChange)
                            let preview = joined.count > 28 ? String(joined.prefix(27)) + "…" : joined
                            self.showTransientHud(
                                text: "\(self.themeLocale.str(L10n.Capture.qrCopied)): \(preview)",
                                symbol: PinClipIcons.qrCode,
                                tint: DesignTokens.Theme.Status.success.dynamic,
                                screenFrame: targetScreenFrame
                            )
                        }
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.showTransientHud(
                            text: self.themeLocale.str(L10n.Capture.qrFailed),
                            symbol: "xmark.circle.fill",
                            tint: DesignTokens.Theme.Status.danger.dynamic,
                            screenFrame: targetScreenFrame
                        )
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                }
            }

        case .ocr(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify,
                beautifyPreset: payload.beautifyPreset
            ) else { return }
            let appKitRect = NSRect(
                x: screenFrame.origin.x + payload.rect.minX,
                y: screenFrame.maxY - payload.rect.maxY,
                width: payload.rect.width,
                height: payload.rect.height
            )
            openPinPanel(
                imagePath: path,
                isOwnedTempFile: true,
                anchorScreenRect: appKitRect,
                initialMode: .ocr
            )

        case .ocrCopy(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let clientRef = client else { return }
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: false
            ) else { return }
            let targetScreenFrame = screenFrame
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { try? FileManager.default.removeItem(atPath: path) }
                do {
                    let blocks = try clientRef.ocrImageFile(path, detailed: false)
                    let joined = blocks.map(\.text).joined(separator: "\n")
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if blocks.isEmpty || joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.showTransientHud(
                                text: self.themeLocale.str(L10n.Pin.ocrEmpty),
                                symbol: "exclamationmark.circle.fill",
                                tint: DesignTokens.Theme.Status.warning.dynamic,
                                screenFrame: targetScreenFrame
                            )
                        } else {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(joined, forType: .string)
                            PinMotion.haptic(.levelChange)
                            self.showTransientHud(
                                text: "\(self.themeLocale.str(L10n.Capture.ocrCopiedPrefix))\(blocks.count)\(self.themeLocale.str(L10n.Capture.ocrCopiedSuffix))",
                                symbol: "checkmark.circle.fill",
                                tint: DesignTokens.Theme.Status.success.dynamic,
                                screenFrame: targetScreenFrame
                            )
                        }
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.showTransientHud(
                            text: self.themeLocale.str(L10n.Pin.toastOcrFailed),
                            symbol: "xmark.circle.fill",
                            tint: DesignTokens.Theme.Status.danger.dynamic,
                            screenFrame: targetScreenFrame
                        )
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                }
            }

        case .ocrTable(let payload, let format):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let clientRef = client else { return }
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: false
            ) else { return }
            let targetScreenFrame = screenFrame
            let formatLabel = format == .tsv ? "TSV" : "Markdown"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { try? FileManager.default.removeItem(atPath: path) }
                do {
                    let table = try clientRef.ocrTableFromImageFile(path)
                    let output = format == .tsv ? table.tsv : table.markdown
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if table.rows == 0 || output.isEmpty {
                            self.showTransientHud(
                                text: self.themeLocale.str(L10n.Pin.tableEmpty),
                                symbol: "exclamationmark.circle.fill",
                                tint: DesignTokens.Theme.Status.warning.dynamic,
                                screenFrame: targetScreenFrame
                            )
                        } else {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(output, forType: .string)
                            PinMotion.haptic(.levelChange)
                            self.showTransientHud(
                                text: "\(self.themeLocale.str(L10n.Pin.tableCopiedPrefix))\(table.rows)×\(table.cols) (\(formatLabel))",
                                symbol: "checkmark.circle.fill",
                                tint: DesignTokens.Theme.Status.success.dynamic,
                                screenFrame: targetScreenFrame
                            )
                        }
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.showTransientHud(
                            text: self.themeLocale.str(L10n.Pin.toastOcrFailed),
                            symbol: "xmark.circle.fill",
                            tint: DesignTokens.Theme.Status.danger.dynamic,
                            screenFrame: targetScreenFrame
                        )
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                }
            }

        case .translate(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage
            ) else { return }
            let appKitRect = NSRect(
                x: screenFrame.origin.x + payload.rect.minX,
                y: screenFrame.maxY - payload.rect.maxY,
                width: payload.rect.width,
                height: payload.rect.height
            )
            openPinPanel(
                imagePath: path,
                isOwnedTempFile: true,
                anchorScreenRect: appKitRect,
                initialMode: .translate
            )

        case .record(let localRect):
            recordLastCaptureRegion(snapshot: snapshot, rect: localRect)
            let appKitRect = NSRect(
                x: screenFrame.origin.x + localRect.minX,
                y: screenFrame.maxY - localRect.maxY,
                width: localRect.width,
                height: localRect.height
            )
            // Convert AppKit bottom-left screen rect to Quartz/ScreenCaptureKit top-left global rect
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let quartzRect = CGRect(
                x: appKitRect.minX,
                y: primaryHeight - appKitRect.maxY,
                width: appKitRect.width,
                height: appKitRect.height
            )
            let scale = max(snapshot.screen.backingScaleFactor, 1.0)
            let controller = RecordRegionController(
                client: client,
                locale: themeLocale,
                screenFrame: screenFrame,
                appKitRect: appKitRect,
                quartzRect: quartzRect,
                backingScale: scale,
                onFinished: { [weak self] result, targetScreenFrame in
                    guard let self else { return }
                    let name = URL(fileURLWithPath: result.path).lastPathComponent
                    self.showTransientHud(
                        text: "\(self.themeLocale.str(L10n.Record.savedPrefix))\(name)",
                        symbol: "checkmark.circle.fill",
                        tint: DesignTokens.Theme.Status.success.dynamic,
                        screenFrame: targetScreenFrame
                    )
                    self.scheduleMemoryTrim(delay: 0.35)
                },
                onFailed: { [weak self] msg, targetScreenFrame in
                    guard let self else { return }
                    let text = msg.isEmpty ? self.themeLocale.str(L10n.Record.failed) : msg
                    self.showTransientHud(
                        text: text,
                        symbol: "exclamationmark.triangle.fill",
                        tint: DesignTokens.Theme.Status.danger.dynamic,
                        screenFrame: targetScreenFrame
                    )
                    self.scheduleMemoryTrim(delay: 0.35)
                },
                onClose: { [weak self] in
                    self?.recordRegionController = nil
                }
            )
            recordRegionController = controller
            controller.show()

        case .scroll(let localRect):
            recordLastCaptureRegion(snapshot: snapshot, rect: localRect)
            if scrollCaptureController?.isExportLocked == true { return }
            let appKitRect = NSRect(
                x: screenFrame.origin.x + localRect.minX,
                y: screenFrame.maxY - localRect.maxY,
                width: localRect.width,
                height: localRect.height
            )
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let quartzRect = CGRect(
                x: appKitRect.minX,
                y: primaryHeight - appKitRect.maxY,
                width: appKitRect.width,
                height: appKitRect.height
            )
            let scale = max(snapshot.screen.backingScaleFactor, 1.0)
            let exporter = MacAppScrollExporter(
                client: client,
                isChinese: themeLocale.isChinese,
                onPin: { [weak self] path in
                    guard let self else { return false }
                    return self.openPinPanel(
                        imagePath: path,
                        isOwnedTempFile: true,
                        anchorScreenRect: nil,
                        initialMode: .pin,
                        deleteTempFileOnInitFailure: false
                    )
                }
            )
            let controller = ScrollCaptureController(
                client: client,
                exporter: exporter,
                locale: themeLocale,
                displayID: snapshot.displayID,
                screenFrame: screenFrame,
                appKitRect: appKitRect,
                quartzRect: quartzRect,
                backingScale: scale,
                onExportSucceededToast: { [weak self] msg, targetScreenFrame in
                    guard let self else { return }
                    self.showTransientHud(
                        text: msg,
                        symbol: PinClipIcons.scrollReady,
                        tint: DesignTokens.Theme.Status.success.dynamic,
                        screenFrame: targetScreenFrame
                    )
                    self.scheduleMemoryTrim(delay: 0.35)
                },
                onNoticeToast: { [weak self] msg, targetScreenFrame in
                    guard let self else { return }
                    self.showTransientHud(
                        text: msg,
                        symbol: PinClipIcons.scrollWarning,
                        tint: DesignTokens.Theme.Status.warning.dynamic,
                        screenFrame: targetScreenFrame
                    )
                },
                onClose: { [weak self] in
                    self?.scrollCaptureController = nil
                    self?.scheduleMemoryTrim(delay: 0.35)
                }
            )
            scrollCaptureController = controller
            controller.show()

        case .copy(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify,
                beautifyPreset: payload.beautifyPreset
            ) else { return }
            defer {
                try? FileManager.default.removeItem(atPath: path)
                scheduleMemoryTrim(delay: 0.35)
            }
            try? client.copyImageFileToClipboard(path)

        case .save(let payload):
            recordLastCaptureRegion(snapshot: snapshot, rect: payload.rect)
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify,
                beautifyPreset: payload.beautifyPreset
            ) else { return }
            defer {
                try? FileManager.default.removeItem(atPath: path)
                scheduleMemoryTrim(delay: 0.35)
            }
            _ = try? client.saveImageFileToDesktop(path)
        }
    }

    private func showTransientHud(
        text: String,
        symbol: String,
        tint: NSColor,
        screenFrame: NSRect
    ) {
        transientHudDismissWorkItem?.cancel()
        transientHudPanel?.orderOut(nil)
        transientHudPanel = nil

        let hudView = PinHUDAppKitView(frame: .zero)
        hudView.translatesAutoresizingMaskIntoConstraints = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 44))
        host.addSubview(hudView)
        NSLayoutConstraint.activate([
            hudView.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            hudView.centerYAnchor.constraint(equalTo: host.centerYAnchor)
        ])

        let panelW: CGFloat = 320
        let panelH: CGFloat = 44
        let origin = NSPoint(
            x: screenFrame.midX - panelW / 2,
            y: screenFrame.minY + 72
        )
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: panelW, height: panelH)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = host
        panel.orderFrontRegardless()
        transientHudPanel = panel

        hudView.show(text: text, symbol: symbol, tint: tint, duration: 1.6)

        let dismiss = DispatchWorkItem { [weak self] in
            self?.transientHudDismissWorkItem = nil
            self?.transientHudPanel?.orderOut(nil)
            self?.transientHudPanel = nil
        }
        transientHudDismissWorkItem = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.9, execute: dismiss)
    }

    private func showScreenRecordingPermissionAlert() {
        ThemeLocaleService.activateApp()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = themeLocale.str(L10n.Capture.permissionTitle)
        alert.informativeText = themeLocale.str(L10n.Capture.permissionDesc)
        alert.addButton(withTitle: themeLocale.str(L10n.Common.open))
        alert.addButton(withTitle: themeLocale.str(L10n.Common.cancel))
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openClipboardImageTranslation(imagePath: String) {
        let fileManager = FileManager.default
        let snapshot = fileManager.temporaryDirectory.appendingPathComponent("pinclip_pin_\(UUID().uuidString).png")
        do {
            try fileManager.copyItem(at: URL(fileURLWithPath: imagePath), to: snapshot)
            openPinPanel(imagePath: snapshot.path, isOwnedTempFile: true, initialMode: .translate)
        } catch {
            try? fileManager.removeItem(at: snapshot)
            let cursor = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main else { return }
            showTransientHud(
                text: themeLocale.str(L10n.Pin.toastTranslateFailed),
                symbol: "exclamationmark.triangle.fill",
                tint: DesignTokens.Theme.Status.danger.dynamic,
                screenFrame: screen.visibleFrame
            )
        }
    }

    @discardableResult
    private func openPinPanel(
        imagePath: String,
        isOwnedTempFile: Bool,
        anchorScreenRect: NSRect? = nil,
        initialMode: PinInitialMode = .pin,
        deleteTempFileOnInitFailure: Bool = true
    ) -> Bool {
        let id = UUID()
        guard let pin = PinPanelController(
            id: id,
            client: client,
            locale: themeLocale,
            imagePath: imagePath,
            isOwnedTempFile: isOwnedTempFile,
            anchorScreenRect: anchorScreenRect,
            initialMode: initialMode,
            onClickThroughChanged: { [weak self] pinId, enabled in
                self?.handlePinClickThroughChanged(id: pinId, enabled: enabled)
            },
            onAnnotate: { [weak self] pinId, sourcePath in
                self?.openEditorFromPin(pinId: pinId, imagePath: sourcePath)
            },
            onClose: { [weak self] closedId in
                guard let self else { return }
                self.pinControllers[closedId] = nil
                self.handlePinClickThroughChanged(id: closedId, enabled: false)
                if self.pinControllers.isEmpty && self.textPinControllers.isEmpty {
                    self.arePinsHidden = false
                }
                self.refreshStatusMenu()
                self.scheduleMemoryTrim()
            }
        ) else {
            if isOwnedTempFile && deleteTempFileOnInitFailure {
                try? FileManager.default.removeItem(atPath: imagePath)
            }
            return false
        }
        pinControllers[id] = pin
        pin.start(hidden: arePinsHidden)
        refreshStatusMenu()
        return true
    }

    private func openEditorForClipboardImage(imagePath: String) {
        openEditorFromPin(pinId: UUID(), imagePath: imagePath)
    }

    private func openEditorFromPin(pinId: UUID, imagePath: String) {
        if let editor = editorsByPin[pinId] {
            editor.show()
            return
        }

        let tmpPath = NSTemporaryDirectory() + "pinclip_pin_edit_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
        do {
            try FileManager.default.copyItem(atPath: imagePath, toPath: tmpPath)
        } catch {
            let cursor = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main {
                showTransientHud(
                    text: themeLocale.str(L10n.Pin.toastEditFailed),
                    symbol: "exclamationmark.triangle.fill",
                    tint: DesignTokens.Theme.Status.danger.dynamic,
                    screenFrame: screen.visibleFrame
                )
            }
            return
        }
        guard let controller = EditorWindowController(
            client: client,
            locale: themeLocale,
            pngPath: tmpPath,
            isOwnedTempFile: true,
            onPin: { [weak self] pinnedPath, owns in
                self?.openPinPanel(imagePath: pinnedPath, isOwnedTempFile: owns)
            },
            onTranslate: { [weak self] transPath, owns in
                self?.openPinPanel(imagePath: transPath, isOwnedTempFile: owns, initialMode: .translate)
            },
            onClose: { [weak self] in
                self?.editorsByPin[pinId] = nil
                self?.scheduleMemoryTrim()
            }
        ) else {
            try? FileManager.default.removeItem(atPath: tmpPath)
            return
        }
        editorsByPin[pinId] = controller
        controller.show()
    }

    private func openTextPin(text: String, isCode: Bool) {
        let id = UUID()
        let controller = TextPinPanelController(
            id: id,
            text: text,
            isCode: isCode,
            locale: themeLocale,
            onClickThroughChanged: { [weak self] pinId, enabled in
                self?.handlePinClickThroughChanged(id: pinId, enabled: enabled)
            },
            onClose: { [weak self] closedId in
                guard let self else { return }
                self.textPinControllers[closedId] = nil
                self.handlePinClickThroughChanged(id: closedId, enabled: false)
                if self.pinControllers.isEmpty && self.textPinControllers.isEmpty {
                    self.arePinsHidden = false
                }
                self.refreshStatusMenu()
                self.scheduleMemoryTrim()
            }
        )
        textPinControllers[id] = controller
        controller.start(hidden: arePinsHidden)
        refreshStatusMenu()
    }

    private func handlePinClickThroughChanged(id: UUID, enabled: Bool) {
        let changed: Bool
        if enabled {
            changed = clickThroughPinIds.insert(id).inserted
        } else {
            changed = clickThroughPinIds.remove(id) != nil
        }
        if changed {
            refreshStatusMenu()
        }
    }

    private func unlockAllClickThroughPins() {
        let ids = clickThroughPinIds
        for id in ids {
            pinControllers[id]?.setClickThrough(false)
            textPinControllers[id]?.setClickThrough(false)
        }
        clickThroughPinIds.removeAll()
        refreshStatusMenu()
    }

    func openSettings(section: SettingsSection? = nil) {
        if let existing = settingsController {
            if let section {
                existing.viewModel.selectedSection = section
            }
            existing.show()
            return
        }
        let actions = SettingsQuickActions(
            openClipboard: { [weak self] in self?.toggleClipboardPanel() },
            openTranslate: { [weak self] in self?.openTranslate(text: "") },
            openTranslateWithText: { [weak self] text in self?.openTranslate(text: text) },
            startScreenshotTranslate: { [weak self] in self?.triggerNativeMacScreenshot(mode: .translate) },
            startScreenshotPin: { [weak self] in self?.triggerNativeMacScreenshot(mode: .annotate) },
            suspendHotKeys: { [weak self] in self?.hotKeyManager.suspend() },
            resumeHotKeys: { [weak self] in self?.hotKeyManager.resume() }
        )
        let created = SettingsWindowController(
            client: client,
            locale: themeLocale,
            actions: actions,
            onClose: { [weak self] in
                self?.settingsController = nil
                self?.scheduleMemoryTrim()
            }
        )
        if let section {
            created.viewModel.selectedSection = section
        }
        settingsController = created
        created.show()
    }
}

// MARK: - Window Controllers (Deterministic Memory Ownership)

private final class ClipboardPanelController {
    private let client: PinClipClient
    private let locale: ThemeLocaleService
    private let idleTeardownSeconds: TimeInterval
    private let onTeardown: () -> Void

    private var viewModel: ClipboardViewModel?
    private var rootView: ClipboardPanelNSView?
    private var panel: FloatingPanel?
    private var keyMonitor: Any?
    private var idleWorkItem: DispatchWorkItem?
    private var animator: WindowAnimator?
    private var isHiding = false

    var isVisible: Bool { panel?.isVisible == true }

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        idleTeardownSeconds: TimeInterval,
        showFilePasteFailure: @escaping (FilePasteFailure) -> Void,
        onTranslateText: @escaping (String) -> Void,
        onTranslateImage: @escaping (String) -> Void,
        onAnnotateImage: @escaping (String) -> Void,
        onPinText: @escaping (String, Bool) -> Void,
        onPinImage: @escaping (String) -> Void,
        onTeardown: @escaping () -> Void
    ) {
        self.client = client
        self.locale = locale
        self.idleTeardownSeconds = idleTeardownSeconds
        self.onTeardown = onTeardown

        let vm = ClipboardViewModel(
            client: client,
            onDismiss: { [weak self] restoreFocus, afterClose in
                _ = self?.hide(restoreFocus: restoreFocus, afterClose: afterClose)
            },
            showFilePasteFailure: showFilePasteFailure,
            onTranslateText: onTranslateText,
            onTranslateImage: onTranslateImage,
            onAnnotateImage: onAnnotateImage,
            onPinText: onPinText,
            onPinImage: onPinImage
        )
        self.viewModel = vm

        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 580),
            styleMask: [.borderless, .nonactivatingPanel]
        )
        let contentView = ClipboardPanelNSView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 580),
            vm: vm,
            locale: locale
        )
        panel.contentView = contentView
        panel.onEscape = { [weak self] in
            self?.viewModel?.handleEscape()
        }
        panel.onResignKeyCallback = { [weak self] in
            guard let self, self.isVisible else { return }
            self.hide(restoreFocus: false)
        }
        self.rootView = contentView
        self.panel = panel
    }

    deinit {
        removeKeyMonitor()
        idleWorkItem?.cancel()
    }

    func show() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
        isHiding = false
        viewModel?.prepareForOpen()
        guard let panel else { return }

        panel.positionNearCursor()
        if animator == nil {
            animator = WindowAnimator(window: panel)
        }

        // Anchor the spring at the cursor so the panel grows out of its trigger.
        let mouse = NSEvent.mouseLocation
        let anchor = NSPoint(x: mouse.x - panel.frame.minX, y: mouse.y - panel.frame.minY)
        animator?.animateIn(anchor: anchor)

        ThemeLocaleService.activateApp()
        rootView?.focusSearchField()
        installKeyMonitor()
    }

    @discardableResult
    func hide(restoreFocus: Bool, afterClose: (() -> Void)? = nil) -> Bool {
        guard !isHiding else { return false }
        isHiding = true
        removeKeyMonitor()
        viewModel?.handleWillHide()
        if restoreFocus {
            client.restorePreviousApp()
        }

        guard let animator else {
            panel?.orderOut(nil)
            isHiding = false
            scheduleIdleTeardown()
            afterClose?()
            return true
        }

        animator.animateOut { [weak self] in
            guard let self else { return }
            self.isHiding = false
            self.scheduleIdleTeardown()
            afterClose?()
        }
        return true
    }

    func notifyClipboardChanged() {
        guard isVisible else { return }
        viewModel?.handleExternalClipboardChange()
    }

    func teardown() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
        removeKeyMonitor()
        animator?.cancelPendingHide()
        animator = nil
        rootView?.teardown()
        rootView = nil
        panel?.orderOut(nil)
        panel?.setFrame(NSRect(x: 0, y: 0, width: 1, height: 1), display: false)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        viewModel = nil
        ThumbnailCache.shared.clearAll()
    }

    private func scheduleIdleTeardown() {
        idleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isVisible else { return }
            self.teardown()
            self.onTeardown()
        }
        idleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleTeardownSeconds, execute: work)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, panel.isKeyWindow,
                  event.window == nil || event.window === panel,
                  let vm = self.viewModel else { return event }
            // While editing, let the text view own all keys (Esc / ⌘↩ handled by the overlay).
            if vm.isEditing { return event }
            // Never intercept Space / Enter / Arrows / Esc / Tab while an IME (e.g. Chinese Pinyin)
            // is actively composing marked text in the search field.
            if let textInput = panel.firstResponder as? NSTextInputClient, textInput.hasMarkedText() {
                return event
            }
            if vm.isDiffOpen {
                if Int(event.keyCode) == kVK_Escape {
                    vm.handleEscape()
                    return nil
                }
                return event
            }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // ⌘1 - ⌘9 instant paste of top 9 visible items
            if mods == .command {
                let digitMap: [Int: Int] = [
                    kVK_ANSI_1: 0, kVK_ANSI_2: 1, kVK_ANSI_3: 2,
                    kVK_ANSI_4: 3, kVK_ANSI_5: 4, kVK_ANSI_6: 5,
                    kVK_ANSI_7: 6, kVK_ANSI_8: 7, kVK_ANSI_9: 8
                ]
                if let idx = digitMap[Int(event.keyCode)] {
                    vm.pasteAtIndex(idx)
                    return nil
                }
            }

            switch Int(event.keyCode) {
            case kVK_DownArrow:
                vm.moveSelection(delta: 1)
                return nil
            case kVK_UpArrow:
                vm.moveSelection(delta: -1)
                return nil
            case kVK_Tab:
                vm.cycleFilter(reverse: mods.contains(.shift))
                return nil
            case kVK_Escape:
                vm.handleEscape()
                return nil
            case kVK_Return, kVK_ANSI_KeypadEnter:
                let returnModifiers = mods.intersection([.shift, .command, .option, .control])
                if returnModifiers == .shift, vm.pasteSelectedFilePaths() {
                    return nil
                }
                if returnModifiers.isEmpty {
                    vm.pasteSelected()
                    return nil
                }
                return event
            case kVK_ANSI_E where mods.contains(.command):
                vm.editSelected()
                return nil
            case kVK_ANSI_D where mods.contains(.command):
                vm.diffSelected()
                return nil
            case kVK_ANSI_Y where mods.contains(.command):
                vm.togglePreviewForSelected()
                return nil
            case kVK_Space where mods.isEmpty && vm.query.isEmpty:
                if let editor = self.panel?.firstResponder as? NSTextView, !editor.string.isEmpty {
                    return event
                }
                vm.togglePreviewForSelected()
                return nil
            case kVK_ANSI_P where mods == [.command, .shift]:
                vm.pinSelectedTextToScreen()
                return nil
            case kVK_ANSI_Q where mods == [.command, .shift]:
                vm.enqueueSelectedToPasteStack()
                return nil
            case kVK_ANSI_P where mods.contains(.command):
                vm.togglePinSelected()
                return nil
            case kVK_Delete where mods.contains(.command):
                vm.deleteSelected()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}

private final class TranslatePanelController: NSObject, NSWindowDelegate {
    let viewModel: TranslateViewModel
    private let panel: FloatingPanel
    private let animator: WindowAnimator
    private let onClose: () -> Void
    private var didClose = false

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        onPinText: @escaping (String, Bool) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.viewModel = TranslateViewModel(client: client)
        self.panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 500))
        self.animator = WindowAnimator(window: self.panel)
        self.onClose = onClose
        super.init()

        panel.delegate = self
        panel.contentView = NSHostingView(rootView: TranslateView(vm: viewModel, locale: locale))
        viewModel.onRequestClose = { [weak self] in
            self?.panel.close()
        }
        viewModel.onPinText = onPinText
        panel.onEscape = { [weak self] in
            self?.panel.close()
        }
        panel.centerOnCursorScreen()
    }

    func show(text: String) {
        let wasVisible = panel.isVisible
        viewModel.openForText(text)
        presentPanel(animateEntrance: !wasVisible)
    }

    func show(imagePath: String, isOwnedTempFile: Bool) {
        let wasVisible = panel.isVisible
        viewModel.openForImage(at: imagePath, isOwnedTempFile: isOwnedTempFile)
        presentPanel(animateEntrance: !wasVisible)
    }

    private func presentPanel(animateEntrance: Bool) {
        if animateEntrance {
            animator.animateIn(anchor: nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        ThemeLocaleService.activateApp()
    }

    func closeAndCleanup() {
        animator.cancelPendingHide()
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        viewModel.cancelActiveStream()
        viewModel.speech.stop()
        animator.cancelPendingHide()
        panel.delegate = nil
        panel.contentView = nil
        onClose()
    }
}

private final class SettingsWindowController: NSObject, NSWindowDelegate {
    let viewModel: SettingsViewModel
    private let window: NSWindow
    private let onClose: () -> Void
    private var didClose = false

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        actions: SettingsQuickActions,
        onClose: @escaping () -> Void
    ) {
        self.viewModel = SettingsViewModel(client: client, locale: locale, actions: actions)
        self.window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.onClose = onClose
        super.init()

        #if DEBUG
        window.title = "\(locale.str(L10n.Settings.windowTitle)) [Debug]"
        #else
        window.title = locale.str(L10n.Settings.windowTitle)
        #endif
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 780, height: 540)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let hostingController = NSHostingController(rootView: SettingsView(vm: viewModel, locale: locale))
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        window.setContentSize(NSSize(width: 860, height: 600))
        window.center()
    }

    func show() {
        viewModel.loadAll()
        window.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
    }

    func close() {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        viewModel.stopRecordingShortcut()
        window.delegate = nil
        window.contentViewController = nil
        onClose()
    }
}

private final class PinPanelController: NSObject, NSWindowDelegate {
    private let id: UUID
    private let locale: ThemeLocaleService
    private let viewModel: PinViewModel
    private let panel: FloatingPanel
    private var baseImgW: CGFloat
    private var baseImgH: CGFloat
    private let onClose: (UUID) -> Void
    private var clickThroughPill: PinClickThroughControlPanel?
    private var keyMonitor: Any?
    private var isTranslateBarVisible: Bool
    private var didClose = false
    private var isClosing = false

    init?(
        id: UUID,
        client: PinClipClient,
        locale: ThemeLocaleService,
        imagePath: String,
        isOwnedTempFile: Bool,
        anchorScreenRect: NSRect? = nil,
        initialMode: PinInitialMode = .pin,
        onClickThroughChanged: @escaping (UUID, Bool) -> Void,
        onAnnotate: @escaping (UUID, String) -> Void,
        onClose: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.locale = locale
        self.onClose = onClose
        self.isTranslateBarVisible = (initialMode == .translate)

        // Decode image once and compute true 1:1 logical display size (using real pixel dims / screen scale)
        guard let nsImg = NSImage(contentsOfFile: imagePath) else { return nil }
        let mouseLoc = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        let screenScale = max(targetScreen?.backingScaleFactor ?? 2.0, 1.0)

        let pixelW: CGFloat
        let pixelH: CGFloat
        if let rep = nsImg.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            pixelW = CGFloat(rep.pixelsWide)
            pixelH = CGFloat(rep.pixelsHigh)
        } else {
            pixelW = nsImg.size.width * screenScale
            pixelH = nsImg.size.height * screenScale
        }

        // Exact 1:1 logical size on screen; only scale down proportionally if larger than 88% of screen
        var logicalW = pixelW / screenScale
        var logicalH = pixelH / screenScale
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxInitialW = visibleFrame.width * 0.88
        let maxInitialH = visibleFrame.height * 0.84
        let fitScale = min(1.0, min(maxInitialW / max(logicalW, 1), maxInitialH / max(logicalH, 1)))
        logicalW = round(logicalW * fitScale)
        logicalH = round(logicalH * fitScale)

        // Include transparent outer padding for PixPin-style diffused luminous halo (no clipping)
        let glowPadTotal = PinImageView.glowPadding * 2
        let imgW = max(60, logicalW)
        let imgH = max(40, logicalH)
        self.baseImgW = imgW
        self.baseImgH = imgH

        let translateActive = (initialMode == .translate)
        let initialContentW = translateActive ? max(imgW, PinImageView.minTranslateWidth) : imgW
        let initialContentH = imgH + (translateActive ? PinImageView.translateBarTotalHeight : 0)
        let initialSize = NSSize(
            width: initialContentW + glowPadTotal,
            height: initialContentH + glowPadTotal
        )

        // Prevent shrinking into an unusable speck while preserving exact image aspect ratio
        let minZoomByW = min(1.0, 200.0 / max(imgW, 1))
        let minZoomByH = min(1.0, 120.0 / max(imgH, 1))
        let computedMinZoom = min(1.0, max(0.35, max(minZoomByW, minZoomByH)))

        let floatingPanel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel]
        )
        // Use our custom PixPin diffused luminous halo instead of AppKit's generic grey shadow,
        // and let `PinLiveTextContainerView` handle blank-area drags without fighting Live Text.
        floatingPanel.hasShadow = false
        floatingPanel.isMovableByWindowBackground = false

        final class WeakControllerBox {
            weak var controller: PinPanelController?
        }
        let weakBox = WeakControllerBox()
        let callbacks = PinCallbacks(
            onZoomChanged: { zoom in
                weakBox.controller?.resizePanelForCurrentState(zoom: zoom, anchorImageBottom: false)
            },
            onBaseSizeChanged: { newSize in
                weakBox.controller?.updateBaseImageSize(newSize)
            },
            onOpacityChanged: { [weak floatingPanel] alpha in
                floatingPanel?.alphaValue = alpha
            },
            onClickThroughChanged: { [weak floatingPanel] enabled in
                floatingPanel?.ignoresMouseEvents = enabled
                weakBox.controller?.syncClickThroughPill(enabled: enabled)
                onClickThroughChanged(id, enabled)
            },
            onTranslateBarChanged: { active in
                weakBox.controller?.setTranslateBarVisible(active)
            },
            onAnnotate: { latestPath in
                onAnnotate(id, latestPath)
            },
            onClose: { [weak floatingPanel] in
                if let escape = floatingPanel?.onEscape {
                    escape()
                } else {
                    floatingPanel?.close()
                }
            }
        )

        let vm = PinViewModel(
            client: client,
            locale: locale,
            image: nsImg,
            imagePath: imagePath,
            baseImageSize: NSSize(width: imgW, height: imgH),
            minZoom: computedMinZoom,
            isOwnedTempFile: isOwnedTempFile,
            initialMode: initialMode,
            callbacks: callbacks
        )

        self.viewModel = vm
        self.panel = floatingPanel
        super.init()
        weakBox.controller = self

        panel.delegate = self
        panel.contentView = NSHostingView(rootView: PinImageView(vm: vm, locale: locale))
        panel.onEscape = { [weak self] in
            self?.closeAnimated()
        }
        panel.onScrollWheel = { [weak self] deltaY in
            self?.viewModel.adjustZoom(deltaY: deltaY)
        }
        if let anchor = anchorScreenRect {
            // Keep the image itself aligned right over the screenshot selection rect,
            // with any top translation bar extending cleanly above it (clamped to screen).
            let rawOriginX = round(anchor.midX - initialSize.width / 2)
            let rawOriginY = round(anchor.minY - PinImageView.glowPadding)
            let clampedX = min(
                max(rawOriginX, visibleFrame.minX - PinImageView.glowPadding),
                max(visibleFrame.minX - PinImageView.glowPadding, visibleFrame.maxX - initialSize.width + PinImageView.glowPadding)
            )
            let clampedY = min(
                max(rawOriginY, visibleFrame.minY - PinImageView.glowPadding),
                max(visibleFrame.minY - PinImageView.glowPadding, visibleFrame.maxY - initialSize.height + PinImageView.glowPadding)
            )
            panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
        } else {
            panel.centerOnCursorScreen()
        }
    }

    func refreshPlugins() {
        let previousProviderId = viewModel.selectedProviderId
        viewModel.refreshPlugins()
        if previousProviderId != viewModel.selectedProviderId {
            viewModel.handleProviderOrLanguageChanged()
        }
    }

    private func updateBaseImageSize(_ size: NSSize) {
        baseImgW = size.width
        baseImgH = size.height
        resizePanelForCurrentState(zoom: viewModel.zoom, anchorImageBottom: false)
    }

    private func setTranslateBarVisible(_ visible: Bool) {
        guard isTranslateBarVisible != visible else { return }
        isTranslateBarVisible = visible
        resizePanelForCurrentState(zoom: viewModel.zoom, anchorImageBottom: true)
    }

    private func resizePanelForCurrentState(zoom: CGFloat, anchorImageBottom: Bool) {
        let glowPadTotal = PinImageView.glowPadding * 2
        let scaledW = round(baseImgW * zoom)
        let scaledH = round(baseImgH * zoom)
        let contentW = isTranslateBarVisible ? max(scaledW, PinImageView.minTranslateWidth) : scaledW
        let contentH = scaledH + (isTranslateBarVisible ? PinImageView.translateBarTotalHeight : 0)
        let newW = contentW + glowPadTotal
        let newH = contentH + glowPadTotal

        let oldFrame = panel.frame
        var newX = round(oldFrame.midX - newW / 2)
        var newY = anchorImageBottom ? oldFrame.minY : round(oldFrame.midY - newH / 2)

        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            let minX = visible.minX - PinImageView.glowPadding
            let maxX = max(minX, visible.maxX - newW + PinImageView.glowPadding)
            let minY = visible.minY - PinImageView.glowPadding
            let maxY = max(minY, visible.maxY - newH + PinImageView.glowPadding)
            newX = min(max(newX, minX), maxX)
            newY = min(max(newY, minY), maxY)
        }

        panel.setFrame(
            NSRect(origin: NSPoint(x: newX, y: newY), size: NSSize(width: newW, height: newH)),
            display: true
        )
    }

    deinit {
        clickThroughPill?.detach()
        clickThroughPill = nil
        removeKeyMonitor()
    }

    private func syncClickThroughPill(enabled: Bool) {
        if enabled {
            let pill = PinClickThroughControlPanel(
                locale: locale,
                onUnlock: { [weak self] in self?.setClickThrough(false) },
                onClose: { [weak self] in self?.closeAnimated() }
            )
            let insetX = PinImageView.glowPadding + 7
            let insetY = PinImageView.glowPadding + 7 + (isTranslateBarVisible ? PinImageView.translateBarTotalHeight : 0)
            pill.attach(to: panel, insetTopRight: CGPoint(x: insetX, y: insetY))
            clickThroughPill = pill
        } else {
            clickThroughPill?.detach()
            clickThroughPill = nil
        }
    }

    func start(hidden: Bool) {
        if !hidden { panel.makeKeyAndOrderFront(nil) }
        viewModel.isFocused = panel.isKeyWindow
        installKeyMonitor()
    }

    func setHidden(_ hidden: Bool) {
        if hidden {
            clickThroughPill?.setHidden(true)
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
            if viewModel.isClickThrough {
                clickThroughPill?.setHidden(false)
            }
        }
    }

    func closeAnimated() {
        guard !isClosing && !didClose else { return }
        isClosing = true
        removeKeyMonitor()
        clickThroughPill?.detach()
        clickThroughPill = nil

        guard PinMotion.allowsFade, let contentView = panel.contentView else {
            panel.close()
            return
        }

        if contentView.wantsLayer != true {
            contentView.wantsLayer = true
        }
        let duration = DesignTokens.Motion.Duration.fast
        if PinMotion.allowsTransform, let layer = contentView.layer {
            let cx = layer.bounds.midX
            let cy = layer.bounds.midY
            var to = CATransform3DIdentity
            to = CATransform3DTranslate(to, cx, cy, 0)
            to = CATransform3DScale(to, 0.92, 0.92, 1)
            to = CATransform3DTranslate(to, -cx, -cy, 0)

            layer.transform = to
            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            scaleAnim.toValue = NSValue(caTransform3D: to)
            scaleAnim.duration = duration
            scaleAnim.timingFunction = PinMotion.exitTimingFunction
            layer.add(scaleAnim, forKey: "pin.close.scale")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = PinMotion.exitTimingFunction
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.panel.close()
        })
    }

    func setClickThrough(_ enabled: Bool) {
        viewModel.setClickThrough(enabled)
    }

    func closeAndCleanup() {
        panel.close()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        viewModel.isFocused = true
    }

    func windowDidResignKey(_ notification: Notification) {
        viewModel.isFocused = false
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            switch Int(event.keyCode) {
            case kVK_Escape:
                self.closeAnimated()
                return nil
            case kVK_ANSI_O where mods == .shift:
                if !event.isARepeat {
                    self.viewModel.rescanOcr()
                }
                return nil
            case kVK_ANSI_O where mods.isEmpty:
                self.viewModel.toggleOcrSelectMode()
                return nil
            case kVK_ANSI_T where mods.isEmpty:
                self.viewModel.toggleTranslate()
                return nil
            case kVK_ANSI_E where mods.isEmpty:
                self.viewModel.openAnnotateEditor()
                return nil
            case kVK_ANSI_R where mods.isEmpty:
                self.viewModel.rotateClockwise90()
                return nil
            case kVK_ANSI_H where mods.isEmpty:
                self.viewModel.flipHorizontal()
                return nil
            case kVK_ANSI_X where mods.isEmpty:
                self.viewModel.toggleClickThrough()
                return nil
            case kVK_ANSI_0 where mods.contains(.command):
                self.viewModel.resetZoom()
                return nil
            case kVK_ANSI_C where mods.contains(.command):
                if self.viewModel.isTranslateActive, self.viewModel.showTranslatedOverlay,
                   self.viewModel.translationResult?.blocks.isEmpty == false {
                    return event
                }
                if self.viewModel.hasActiveTextSelection {
                    if self.viewModel.copySelectedText() {
                        return nil
                    }
                    return event
                }
                self.viewModel.copyImage()
                return nil
            case kVK_ANSI_S where mods.contains(.command):
                self.viewModel.saveToDesktop()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        removeKeyMonitor()
        clickThroughPill?.detach()
        clickThroughPill = nil
        panel.delegate = nil
        panel.contentView = nil
        onClose(id)
    }
}

private final class ScreenshotOverlayController: NSObject, NSWindowDelegate {
    private let panel: ScreenshotOverlayPanel
    private var overlayView: ScreenshotOverlayNSView?
    private let onClose: () -> Void
    private var didClose = false

    init(
        snapshot: FrozenScreenSnapshot,
        isChinese: Bool,
        captureMode: ScreenshotCaptureMode,
        lastRegion: CGRect? = nil,
        initialSelection: CGRect? = nil,
        client: PinClipClient,
        onAction: @escaping (ScreenshotOverlayAction) -> Void,
        onClose: @escaping () -> Void
    ) {
        let frame = snapshot.screen.frame
        let overlay = ScreenshotOverlayNSView(
            frame: NSRect(origin: .zero, size: frame.size),
            snapshot: snapshot,
            isChinese: isChinese,
            captureMode: captureMode,
            lastRegion: lastRegion,
            initialSelection: initialSelection,
            client: client,
            onAction: onAction
        )
        self.panel = ScreenshotOverlayPanel(screenFrame: frame)
        self.overlayView = overlay
        self.onClose = onClose
        super.init()

        panel.delegate = self
        panel.contentView = overlay
    }

    func show() {
        panel.setFrame(panel.frame, display: true)
        panel.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
        if let overlayView {
            panel.makeFirstResponder(overlayView)
        }
    }

    func closeAndCleanup() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        panel.delegate = nil
        panel.orderOut(nil)
        panel.setFrame(NSRect(x: 0, y: 0, width: 1, height: 1), display: false)
        panel.contentView = nil
        overlayView = nil
        onClose()
    }
}

private final class EditorWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private var viewModel: EditorViewModel?
    private let onClose: () -> Void
    private var didClose = false

    init?(
        client: PinClipClient,
        locale: ThemeLocaleService,
        pngPath: String,
        isOwnedTempFile: Bool,
        onPin: @escaping (String, Bool) -> Void,
        onTranslate: @escaping (String, Bool) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onClose = onClose
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = locale.str(L10n.Editor.windowTitle)
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 920, height: 500)

        let callbacks = EditorCallbacks(
            onPin: onPin,
            onTranslate: onTranslate,
            onClose: { [weak win] in
                win?.close()
            }
        )
        guard let vm = EditorViewModel(
            client: client,
            pngPath: pngPath,
            isOwnedTempFile: isOwnedTempFile,
            callbacks: callbacks
        ) else {
            return nil
        }

        self.window = win
        self.viewModel = vm
        super.init()

        win.delegate = self
        win.contentViewController = NSHostingController(rootView: EditorView(vm: vm, locale: locale))

        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let screenScale = max(targetScreen?.backingScaleFactor ?? 2.0, 1.0)
        let imgLogicalW = CGFloat(vm.imageWidth) / screenScale
        let imgLogicalH = CGFloat(vm.imageHeight) / screenScale
        let desiredW = min(visible.width * 0.9, max(1020, imgLogicalW + 120))
        let desiredH = min(visible.height * 0.88, max(640, imgLogicalH + 180))
        win.setContentSize(NSSize(width: round(desiredW), height: round(desiredH)))
        win.center()
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // The source pin stays floating while its editor is open.
        window.level = .floating
    }

    func windowDidResignKey(_ notification: Notification) {
        window.level = .normal
    }

    func closeAndCleanup() {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        window.delegate = nil
        window.contentViewController = nil
        viewModel = nil
        onClose()
    }
}
