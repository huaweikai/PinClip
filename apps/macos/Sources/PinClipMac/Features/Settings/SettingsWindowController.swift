import AppKit
import SwiftUI

final class SettingsWindowController: NSObject, NSWindowDelegate {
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
