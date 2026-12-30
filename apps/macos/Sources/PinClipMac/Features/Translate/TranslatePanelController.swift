import AppKit
import SwiftUI

final class TranslatePanelController: NSObject, NSWindowDelegate {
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
