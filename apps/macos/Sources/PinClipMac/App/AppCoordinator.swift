import AppKit
import Carbon
import Darwin
import SwiftUI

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
    private var translateController: TranslatePanelController?
    private var settingsController: SettingsWindowController?
    private var screenshotController: ScreenshotOverlayController?
    private var isCapturingScreenshot = false
    private var pinControllers: [UUID: PinPanelController] = [:]
    private var textPinControllers: [UUID: TextPinPanelController] = [:]
    private var clickThroughPinIds: Set<UUID> = []
    private var memoryTrimWorkItem: DispatchWorkItem?
    private var autoBackupTimer: DispatchSourceTimer?
    private var transientHudPanel: NSPanel?
    private var transientHudDismissWorkItem: DispatchWorkItem?

    func start() {
        URLCache.shared.memoryCapacity = 0
        URLCache.shared.diskCapacity = 0

        do {
            client = try PinClipClient()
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
        screenshotController?.closeAndCleanup()
        screenshotController = nil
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
        case .pluginsChanged:
            translateController?.viewModel.refreshPlugins()
            settingsController?.viewModel.loadAll()
        case .historyChanged:
            settingsController?.viewModel.handleHistoryChanged()
        case .shortcutsChanged:
            if let shortcuts = try? client.getShortcuts() {
                _ = hotKeyManager.apply(config: shortcuts)
            }
            refreshStatusMenu()
        case .languageChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
            refreshStatusMenu()
        case .themeChanged, .motionChanged, .pinGlowChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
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

    // MARK: - Status Bar

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let icon = PinVectorIconRenderer.menuBarTemplateImage(pointSize: 18)
            icon.accessibilityDescription = "PinClip"
            button.image = icon
        }
    }

    private func refreshStatusMenu() {
        let sc = (try? client.getShortcuts()) ?? ShortcutConfig(
            clipboard: "Alt+V",
            screenshot: "Alt+A",
            translate: "Alt+T"
        )
        let clipKey = HotKeyManager.formatDisplay(sc.clipboard)
        let transKey = HotKeyManager.formatDisplay(sc.translate)
        let shotPinKey = HotKeyManager.formatDisplay(sc.screenshot)

        let menu = NSMenu()
        if !clickThroughPinIds.isEmpty {
            let unlockTitle = "\(themeLocale.str(L10n.Menu.unlockPinPassthrough)) (\(clickThroughPinIds.count))"
            menu.addItem(withTitle: unlockTitle, action: #selector(menuUnlockPinPassthrough), keyEquivalent: "")
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.clipboard)) (\(clipKey))", action: #selector(menuClipboard), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.translate)) (\(transKey))", action: #selector(menuTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.str(L10n.Menu.screenshotPin)) (\(shotPinKey))", action: #selector(menuScreenshotPin), keyEquivalent: "")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.screenshotTranslate), action: #selector(menuScreenshotTranslate), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.settings), action: #selector(menuSettings), keyEquivalent: ",")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.about), action: #selector(menuAbout), keyEquivalent: "")
        menu.addItem(withTitle: themeLocale.str(L10n.Menu.quit), action: #selector(menuQuit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    @objc private func menuClipboard() { toggleClipboardPanel() }
    @objc private func menuUnlockPinPassthrough() { unlockAllClickThroughPins() }
    @objc private func menuTranslate() { openTranslate(text: "") }
    @objc private func menuScreenshotTranslate() { triggerNativeMacScreenshot(forTranslate: true) }
    @objc private func menuScreenshotPin() { triggerNativeMacScreenshot(forTranslate: false) }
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
            triggerNativeMacScreenshot(forTranslate: false)
        }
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
                onTranslateText: { [weak self] text in
                    self?.openTranslate(text: text)
                },
                onTranslateImage: { [weak self] path in
                    self?.openTranslate(imagePath: path, isOwnedTempFile: false)
                },
                onPinText: { [weak self] text, isCode in
                    self?.openTextPin(text: text, isCode: isCode)
                },
                onTeardown: { [weak self] in
                    self?.clipboardController = nil
                    self?.scheduleMemoryTrim()
                }
            )
        }
        clipboardController?.show()
    }

    private func triggerSelectionTranslate() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let selected = self?.client.captureSelectedText() ?? ""
            DispatchQueue.main.async {
                self?.openTranslate(text: selected)
            }
        }
    }

    private func openTranslate(text: String) {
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
            onClose: { [weak self] in
                self?.translateController = nil
                self?.scheduleMemoryTrim()
            }
        )
        translateController = created
        return created
    }

    private func triggerNativeMacScreenshot(forTranslate: Bool) {
        guard !isCapturingScreenshot else { return }

        // Toggle off if overlay is already active
        if let active = screenshotController {
            active.closeAndCleanup()
            screenshotController = nil
            return
        }

        // Verify Screen Recording permission before freezing via ScreenCaptureKit
        let perms = try? client.getPermissions(promptAccessibility: false, promptScreen: false)
        if let perms, !perms.screen_recording {
            _ = try? client.getPermissions(promptAccessibility: false, promptScreen: true)
            showScreenRecordingPermissionAlert()
            return
        }

        isCapturingScreenshot = true
        ScreenFreezeCapture.captureCursorDisplay { [weak self] snapshot in
            guard let self else { return }
            self.isCapturingScreenshot = false
            guard let snapshot else {
                self.showScreenRecordingPermissionAlert()
                return
            }

            let controller = ScreenshotOverlayController(
                snapshot: snapshot,
                isChinese: self.themeLocale.isChinese,
                autoTranslateMode: forTranslate,
                onAction: { [weak self] action in
                    self?.handleScreenshotAction(action, snapshot: snapshot)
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

    private func handleScreenshotAction(_ action: ScreenshotOverlayAction, snapshot: FrozenScreenSnapshot) {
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

        case .copyColor(let hex):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(hex, forType: .string)
            scheduleMemoryTrim(delay: 0.25)
            return

        case .pin(let payload):
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify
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
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage
            ) else { return }
            guard let clientRef = client else { return }
            let targetScreenFrame = screenFrame
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    try? FileManager.default.removeItem(atPath: path)
                }
                do {
                    let blocks = try clientRef.ocrImageFile(path)
                    let joined = blocks
                        .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if joined.isEmpty {
                            self.showTransientHud(
                                text: self.themeLocale.str(L10n.Capture.ocrEmpty),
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
                                text: "\(self.themeLocale.str(L10n.Capture.ocrCopied)) (\(joined.count))",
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
                            text: self.themeLocale.str(L10n.Capture.ocrFailed),
                            symbol: "xmark.circle.fill",
                            tint: DesignTokens.Theme.Status.danger.dynamic,
                            screenFrame: targetScreenFrame
                        )
                        self.scheduleMemoryTrim(delay: 0.4)
                    }
                }
            }

        case .translate(let payload):
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage
            ) else { return }
            openTranslate(imagePath: path, isOwnedTempFile: true)

        case .copy(let payload):
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify
            ) else { return }
            defer {
                try? FileManager.default.removeItem(atPath: path)
                scheduleMemoryTrim(delay: 0.35)
            }
            try? client.copyImageFileToClipboard(path)

        case .save(let payload):
            guard let path = ScreenFreezeCapture.exportCroppedPNG(
                from: snapshot,
                localRect: payload.rect,
                viewSize: viewSize,
                annotations: payload.annotations,
                mosaicImage: payload.mosaicImage,
                beautify: payload.beautify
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

    private func openPinPanel(
        imagePath: String,
        isOwnedTempFile: Bool,
        anchorScreenRect: NSRect? = nil
    ) {
        let id = UUID()
        guard let pin = PinPanelController(
            id: id,
            client: client,
            locale: themeLocale,
            imagePath: imagePath,
            isOwnedTempFile: isOwnedTempFile,
            anchorScreenRect: anchorScreenRect,
            onClickThroughChanged: { [weak self] pinId, enabled in
                self?.handlePinClickThroughChanged(id: pinId, enabled: enabled)
            },
            onTranslate: { [weak self] transPath, owned in
                self?.openTranslate(imagePath: transPath, isOwnedTempFile: owned)
            },
            onClose: { [weak self] closedId in
                self?.pinControllers[closedId] = nil
                self?.handlePinClickThroughChanged(id: closedId, enabled: false)
                self?.scheduleMemoryTrim()
            }
        ) else {
            if isOwnedTempFile {
                try? FileManager.default.removeItem(atPath: imagePath)
            }
            return
        }
        pinControllers[id] = pin
        pin.show()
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
                self?.textPinControllers[closedId] = nil
                self?.handlePinClickThroughChanged(id: closedId, enabled: false)
                self?.scheduleMemoryTrim()
            }
        )
        textPinControllers[id] = controller
        controller.show()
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
            startScreenshotTranslate: { [weak self] in self?.triggerNativeMacScreenshot(forTranslate: true) },
            startScreenshotPin: { [weak self] in self?.triggerNativeMacScreenshot(forTranslate: false) },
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
        onTranslateText: @escaping (String) -> Void,
        onTranslateImage: @escaping (String) -> Void,
        onPinText: @escaping (String, Bool) -> Void,
        onTeardown: @escaping () -> Void
    ) {
        self.client = client
        self.locale = locale
        self.idleTeardownSeconds = idleTeardownSeconds
        self.onTeardown = onTeardown

        let vm = ClipboardViewModel(
            client: client,
            onDismiss: { [weak self] restoreFocus in
                self?.hide(restoreFocus: restoreFocus)
            },
            onTranslateText: onTranslateText,
            onTranslateImage: onTranslateImage,
            onPinText: onPinText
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

    func hide(restoreFocus: Bool) {
        guard !isHiding else { return }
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
            return
        }

        animator.animateOut { [weak self] in
            self?.isHiding = false
            self?.scheduleIdleTeardown()
        }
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
            guard let self, self.isVisible, let vm = self.viewModel else { return event }
            // While editing, let the text view own all keys (Esc / ⌘↩ handled by the overlay).
            if vm.isEditing { return event }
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
            case kVK_Return where vm.previewRow != nil:
                vm.pasteSelected()
                return nil
            case kVK_ANSI_E where mods.contains(.command):
                vm.editSelected()
                return nil
            case kVK_ANSI_Y where mods.contains(.command):
                vm.togglePreviewForSelected()
                return nil
            case kVK_Space where mods.isEmpty && vm.query.isEmpty:
                vm.togglePreviewForSelected()
                return nil
            case kVK_ANSI_P where mods == [.command, .shift]:
                vm.pinSelectedTextToScreen()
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

    init(client: PinClipClient, locale: ThemeLocaleService, onClose: @escaping () -> Void) {
        self.viewModel = TranslateViewModel(client: client)
        self.panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480))
        self.animator = WindowAnimator(window: self.panel)
        self.onClose = onClose
        super.init()

        panel.delegate = self
        panel.contentView = NSHostingView(rootView: TranslateView(vm: viewModel, locale: locale))
        viewModel.onRequestClose = { [weak self] in
            self?.panel.close()
        }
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

        window.title = locale.str(L10n.Settings.windowTitle)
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
    private let baseSize: NSSize
    private let onClose: (UUID) -> Void
    private var clickThroughPill: PinClickThroughControlPanel?
    private var keyMonitor: Any?
    private var didClose = false
    private var isClosing = false

    init?(
        id: UUID,
        client: PinClipClient,
        locale: ThemeLocaleService,
        imagePath: String,
        isOwnedTempFile: Bool,
        anchorScreenRect: NSRect? = nil,
        onClickThroughChanged: @escaping (UUID, Bool) -> Void,
        onTranslate: @escaping (_ pngPath: String, _ isOwnedTempFile: Bool) -> Void,
        onClose: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.locale = locale
        self.onClose = onClose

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
        let maxInitialH = visibleFrame.height * 0.88
        let fitScale = min(1.0, min(maxInitialW / max(logicalW, 1), maxInitialH / max(logicalH, 1)))
        logicalW = round(logicalW * fitScale)
        logicalH = round(logicalH * fitScale)

        // Include transparent outer padding for PixPin-style diffused luminous halo (no clipping)
        let glowPadTotal = PinImageView.glowPadding * 2
        let baseImgW = max(60, logicalW)
        let baseImgH = max(40, logicalH)
        let initialSize = NSSize(
            width: baseImgW + glowPadTotal,
            height: baseImgH + glowPadTotal
        )
        self.baseSize = initialSize

        // Prevent shrinking into an unusable speck while preserving exact image aspect ratio
        let minZoomByW = min(1.0, 200.0 / max(baseImgW, 1))
        let minZoomByH = min(1.0, 120.0 / max(baseImgH, 1))
        let computedMinZoom = min(1.0, max(0.35, max(minZoomByW, minZoomByH)))

        let floatingPanel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel]
        )
        // Use our custom PixPin diffused luminous halo instead of AppKit's generic grey shadow
        floatingPanel.hasShadow = false

        final class WeakControllerBox {
            weak var controller: PinPanelController?
        }
        let weakBox = WeakControllerBox()
        let callbacks = PinCallbacks(
            onZoomChanged: { [weak floatingPanel] zoom in
                guard let panel = floatingPanel else { return }
                let oldFrame = panel.frame
                let newW = round(baseImgW * zoom) + glowPadTotal
                let newH = round(baseImgH * zoom) + glowPadTotal
                let newOrigin = NSPoint(
                    x: round(oldFrame.midX - newW / 2),
                    y: round(oldFrame.midY - newH / 2)
                )
                panel.setFrame(NSRect(origin: newOrigin, size: NSSize(width: newW, height: newH)), display: true)
            },
            onOpacityChanged: { [weak floatingPanel] alpha in
                floatingPanel?.alphaValue = alpha
            },
            onClickThroughChanged: { [weak floatingPanel] enabled in
                floatingPanel?.ignoresMouseEvents = enabled
                weakBox.controller?.syncClickThroughPill(enabled: enabled)
                onClickThroughChanged(id, enabled)
            },
            onTranslate: onTranslate,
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
            minZoom: computedMinZoom,
            isOwnedTempFile: isOwnedTempFile,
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
            let panelOrigin = NSPoint(
                x: round(anchor.midX - initialSize.width / 2),
                y: round(anchor.midY - initialSize.height / 2)
            )
            panel.setFrameOrigin(panelOrigin)
        } else {
            panel.centerOnCursorScreen()
        }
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
            let inset = PinImageView.glowPadding + 7
            pill.attach(to: panel, insetTopRight: CGPoint(x: inset, y: inset))
            clickThroughPill = pill
        } else {
            clickThroughPill?.detach()
            clickThroughPill = nil
        }
    }

    func show() {
        panel.makeKeyAndOrderFront(nil)
        viewModel.isFocused = panel.isKeyWindow
        installKeyMonitor()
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
            case kVK_ANSI_O where mods.isEmpty:
                self.viewModel.toggleOcr()
                return nil
            case kVK_ANSI_X where mods.isEmpty:
                self.viewModel.toggleClickThrough()
                return nil
            case kVK_ANSI_0 where mods.contains(.command):
                self.viewModel.resetZoom()
                return nil
            case kVK_ANSI_C where mods.contains(.command) && !self.viewModel.isOcrActive:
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
        autoTranslateMode: Bool,
        onAction: @escaping (ScreenshotOverlayAction) -> Void,
        onClose: @escaping () -> Void
    ) {
        let frame = snapshot.screen.frame
        let overlay = ScreenshotOverlayNSView(
            frame: NSRect(origin: .zero, size: frame.size),
            snapshot: snapshot,
            isChinese: isChinese,
            autoTranslateMode: autoTranslateMode,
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
