import AppKit
import SwiftUI

@main
final class PinClipAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var client: PinClipClient!
    private var hotKeyManager: HotKeyManager!
    private var clipboardPanel: FloatingPanel?
    private var translatePanel: FloatingPanel?
    private var translateVM: TranslateViewModel?
    private var settingsWindow: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = PinClipAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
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

        client.startClipboardWatcher()
        setupStatusBar()

        hotKeyManager = HotKeyManager { [weak self] action in
            self?.handleAction(action)
        }
        hotKeyManager.registerDefaults()
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "PinClip")
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "剪贴板历史 (⌥V)", action: #selector(menuClipboard), keyEquivalent: "")
        menu.addItem(withTitle: "划词 / 文本翻译 (⌥T)", action: #selector(menuTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "截图翻译 (⌥S)", action: #selector(menuScreenshotTranslate), keyEquivalent: "")
        menu.addItem(withTitle: "截图 & 贴图 (⌥A)", action: #selector(menuScreenshotPin), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置...", action: #selector(menuSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "退出 PinClip", action: #selector(menuQuit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    private func handleAction(_ action: MacHotKeyAction) {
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

    @objc private func menuClipboard() { toggleClipboardPanel() }
    @objc private func menuTranslate() { openTranslate(text: "") }
    @objc private func menuScreenshotTranslate() { triggerNativeMacScreenshot(forTranslate: true) }
    @objc private func menuScreenshotPin() { triggerNativeMacScreenshot(forTranslate: false) }
    @objc private func menuSettings() { openSettings() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    private func toggleClipboardPanel() {
        if let panel = clipboardPanel, panel.isVisible {
            panel.orderOut(nil)
            client.restorePreviousApp()
            return
        }

        client.captureFrontmostApp()
        if clipboardPanel == nil {
            let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 560))
            let view = ClipboardPanelView(
                client: client,
                onDismiss: { [weak panel] in panel?.orderOut(nil) },
                onTranslateText: { [weak self] text in self?.openTranslate(text: text) }
            )
            panel.contentView = NSHostingView(rootView: view)
            clipboardPanel = panel
        }
        clipboardPanel?.center()
        clipboardPanel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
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
        ensureTranslatePanel()
        translateVM?.sourceText = text
        translateVM?.imagePath = nil
        translatePanel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !text.isEmpty {
            translateVM?.translateCurrentText()
        }
    }

    private func ensureTranslatePanel() {
        if translatePanel == nil {
            let vm = TranslateViewModel(client: client)
            translateVM = vm
            let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 480))
            panel.contentView = NSHostingView(rootView: TranslateView(vm: vm))
            panel.center()
            translatePanel = panel
        }
    }

    private func triggerNativeMacScreenshot(forTranslate: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tmpPath = NSTemporaryDirectory() + "pinclip_mac_\(Int(Date().timeIntervalSince1970 * 1000)).png"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-i", "-x", "-o", "-t", "png", tmpPath]
            try? proc.run()
            proc.waitUntilExit()

            guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: tmpPath) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                if forTranslate {
                    self.ensureTranslatePanel()
                    self.translatePanel?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    self.translateVM?.translateImage(at: tmpPath)
                } else {
                    self.openPinPanel(imagePath: tmpPath)
                }
            }
        }
    }

    private func openPinPanel(imagePath: String) {
        guard let nsImg = NSImage(contentsOfFile: imagePath) else { return }
        let size = NSSize(width: min(max(nsImg.size.width / 2, 160), 820), height: min(max(nsImg.size.height / 2, 120), 620))
        let panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: size))
        panel.contentView = NSHostingView(
            rootView: Image(nsImage: nsImg)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 8))
        )
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private func openSettings() {
        if settingsWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 440),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "PinClip Settings"
            win.center()
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: SettingsView(client: client))
            settingsWindow = win
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
