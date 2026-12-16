import AppKit
import Carbon
import SwiftUI

/// Central Coordinator owning app services and deterministic window lifecycles.
/// - Clipboard panel: hybrid lifecycle (hides for 0ms re-open; tears down VM + cache after 120s idle)
/// - Translate / Settings / Pin windows: destroyed immediately on close to keep idle RSS minimal.
final class AppCoordinator: NSObject {
    private static let clipboardIdleTeardownSeconds: TimeInterval = 120

    private let singleInstanceGuard = SingleInstanceGuard()
    private var client: PinClipClient!
    private let themeLocale = ThemeLocaleService()
    private var hotKeyManager: HotKeyManager!
    private var statusItem: NSStatusItem!

    // Window controllers managed with deterministic ownership
    private var clipboardController: ClipboardPanelController?
    private var translateController: TranslatePanelController?
    private var settingsController: SettingsWindowController?
    private var pinControllers: [UUID: PinPanelController] = [:]

    func start() {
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

        setupStatusBar()
        refreshStatusMenu()
        client.startClipboardWatcher()

        #if DEBUG
        openSettings()
        #endif
    }

    func shutdown() {
        hotKeyManager?.unregisterAll()
        clipboardController?.teardown()
        clipboardController = nil
        translateController?.closeAndCleanup()
        translateController = nil
        settingsController?.close()
        settingsController = nil
        for (_, pin) in pinControllers {
            pin.closeAndCleanup()
        }
        pinControllers.removeAll()
        ThumbnailCache.shared.clearAll()
        client?.shutdown()
    }

    // MARK: - Core Events

    private func handleCoreEvent(_ event: PinClipCoreEvent) {
        switch event {
        case .clipboardChanged:
            clipboardController?.notifyClipboardChanged()
        case .pluginsChanged:
            translateController?.viewModel.refreshPlugins()
            settingsController?.viewModel.loadAll()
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
        case .themeChanged:
            if let settings = try? client.getAppSettings() {
                themeLocale.apply(settings: settings)
            }
        }
    }

    // MARK: - Status Bar

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "PinClip")
        }
    }

    private func refreshStatusMenu() {
        let sc = (try? client.getShortcuts()) ?? ShortcutConfig(
            clipboard: "Alt+V",
            screenshot: "Alt+A",
            translate: "Alt+T",
            screenshot_translate: "Alt+S"
        )
        let clipKey = HotKeyManager.formatDisplay(sc.clipboard)
        let transKey = HotKeyManager.formatDisplay(sc.translate)
        let shotTransKey = HotKeyManager.formatDisplay(sc.screenshot_translate)
        let shotPinKey = HotKeyManager.formatDisplay(sc.screenshot)

        let menu = NSMenu()
        menu.addItem(withTitle: "\(themeLocale.t("剪贴板历史", "Clipboard History")) (\(clipKey))", action: #selector(menuClipboard), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.t("划词 / 文本翻译", "Selection Translate")) (\(transKey))", action: #selector(menuTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.t("截图翻译", "Screenshot Translate")) (\(shotTransKey))", action: #selector(menuScreenshotTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "\(themeLocale.t("截图 & 贴图", "Screenshot & Pin")) (\(shotPinKey))", action: #selector(menuScreenshotPin), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: themeLocale.t("设置...", "Settings..."), action: #selector(menuSettings), keyEquivalent: ",")
        menu.addItem(withTitle: themeLocale.t("退出 PinClip", "Quit PinClip"), action: #selector(menuQuit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    @objc private func menuClipboard() { toggleClipboardPanel() }
    @objc private func menuTranslate() { openTranslate(text: "") }
    @objc private func menuScreenshotTranslate() { triggerNativeMacScreenshot(forTranslate: true) }
    @objc private func menuScreenshotPin() { triggerNativeMacScreenshot(forTranslate: false) }
    @objc private func menuSettings() { openSettings() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    // MARK: - Actions

    private func handleHotKey(_ action: MacHotKeyAction) {
        switch action {
        case .clipboard:
            toggleClipboardPanel()
        case .translate:
            triggerSelectionTranslate()
        case .screenshotTranslate:
            triggerNativeMacScreenshot(forTranslate: true)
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
                onTeardown: { [weak self] in
                    self?.clipboardController = nil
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
            }
        )
        translateController = created
        return created
    }

    private func triggerNativeMacScreenshot(forTranslate: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tmpPath = NSTemporaryDirectory() + "pinclip_mac_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-i", "-x", "-o", "-t", "png", tmpPath]
            try? proc.run()
            proc.waitUntilExit()

            guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: tmpPath) else {
                try? FileManager.default.removeItem(atPath: tmpPath)
                return
            }

            DispatchQueue.main.async {
                guard let self else {
                    try? FileManager.default.removeItem(atPath: tmpPath)
                    return
                }
                if forTranslate {
                    self.openTranslate(imagePath: tmpPath, isOwnedTempFile: true)
                } else {
                    self.openPinPanel(imagePath: tmpPath, isOwnedTempFile: true)
                }
            }
        }
    }

    private func openPinPanel(imagePath: String, isOwnedTempFile: Bool) {
        let id = UUID()
        guard let pin = PinPanelController(
            id: id,
            imagePath: imagePath,
            isOwnedTempFile: isOwnedTempFile,
            onClose: { [weak self] closedId in
                self?.pinControllers[closedId] = nil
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

    func openSettings() {
        if let existing = settingsController {
            existing.show()
            return
        }
        let actions = SettingsQuickActions(
            openClipboard: { [weak self] in self?.toggleClipboardPanel() },
            openTranslate: { [weak self] in self?.openTranslate(text: "") },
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
            }
        )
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
    private var panel: FloatingPanel?
    private var keyMonitor: Any?
    private var idleWorkItem: DispatchWorkItem?

    var isVisible: Bool { panel?.isVisible == true }

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        idleTeardownSeconds: TimeInterval,
        onTranslateText: @escaping (String) -> Void,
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
            onTranslateText: onTranslateText
        )
        self.viewModel = vm

        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 560))
        panel.contentView = NSHostingView(rootView: ClipboardPanelView(vm: vm, locale: locale))
        panel.onEscape = { [weak self] in
            self?.hide(restoreFocus: true)
        }
        panel.onResignKeyCallback = { [weak self] in
            guard let self, self.isVisible else { return }
            self.hide(restoreFocus: false)
        }
        self.panel = panel
    }

    deinit {
        removeKeyMonitor()
        idleWorkItem?.cancel()
    }

    func show() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
        viewModel?.prepareForOpen()
        panel?.centerOnCursorScreen()
        panel?.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
        installKeyMonitor()
    }

    func hide(restoreFocus: Bool) {
        removeKeyMonitor()
        panel?.orderOut(nil)
        if restoreFocus {
            client.restorePreviousApp()
        }
        scheduleIdleTeardown()
    }

    func notifyClipboardChanged() {
        guard isVisible else { return }
        viewModel?.handleExternalClipboardChange()
    }

    func teardown() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
        removeKeyMonitor()
        panel?.orderOut(nil)
        panel?.contentView = nil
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
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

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
                vm.dismissAndRestoreFocus()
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
    private let onClose: () -> Void
    private var didClose = false

    init(client: PinClipClient, locale: ThemeLocaleService, onClose: @escaping () -> Void) {
        self.viewModel = TranslateViewModel(client: client)
        self.panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 480))
        self.onClose = onClose
        super.init()

        panel.delegate = self
        panel.contentView = NSHostingView(rootView: TranslateView(vm: viewModel, locale: locale))
        panel.onEscape = { [weak self] in
            self?.panel.close()
        }
        panel.centerOnCursorScreen()
    }

    func show(text: String) {
        viewModel.openForText(text)
        panel.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
    }

    func show(imagePath: String, isOwnedTempFile: Bool) {
        viewModel.openForImage(at: imagePath, isOwnedTempFile: isOwnedTempFile)
        panel.makeKeyAndOrderFront(nil)
        ThemeLocaleService.activateApp()
    }

    func closeAndCleanup() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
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
        self.viewModel = SettingsViewModel(client: client, actions: actions)
        self.window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.onClose = onClose
        super.init()

        window.title = locale.t("PinClip 设置", "PinClip Settings")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: SettingsView(vm: viewModel, locale: locale))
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
        window.contentView = nil
        onClose()
    }
}

private final class PinPanelController: NSObject, NSWindowDelegate {
    private let id: UUID
    private let ownedTempPath: String?
    private let panel: FloatingPanel
    private let onClose: (UUID) -> Void
    private var didClose = false

    init?(id: UUID, imagePath: String, isOwnedTempFile: Bool, onClose: @escaping (UUID) -> Void) {
        guard let nsImg = NSImage(contentsOfFile: imagePath) else { return nil }
        self.id = id
        self.ownedTempPath = isOwnedTempFile ? imagePath : nil
        self.onClose = onClose

        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let logicalW = nsImg.size.width / max(scale, 1.0)
        let logicalH = nsImg.size.height / max(scale, 1.0)
        let size = NSSize(
            width: min(max(logicalW, 140), 840),
            height: min(max(logicalH, 100), 640)
        )
        self.panel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel]
        )
        super.init()

        panel.delegate = self
        panel.contentView = NSHostingView(
            rootView: PinImageView(image: nsImg) { [weak self] in
                self?.panel.close()
            }
        )
        panel.onEscape = { [weak self] in
            self?.panel.close()
        }
        panel.centerOnCursorScreen()
    }

    deinit {
        if let path = ownedTempPath {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    func show() {
        panel.makeKeyAndOrderFront(nil)
    }

    func closeAndCleanup() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        panel.delegate = nil
        panel.contentView = nil
        onClose(id)
    }
}
