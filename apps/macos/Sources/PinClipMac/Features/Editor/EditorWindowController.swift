import AppKit
import SwiftUI

final class EditorWindowController: NSObject, NSWindowDelegate {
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
