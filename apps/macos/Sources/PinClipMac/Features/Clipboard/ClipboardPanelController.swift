import AppKit
import Carbon

final class ClipboardPanelController {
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
        panel.autorecalculatesKeyViewLoop = true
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
            let fromSearch = self.rootView?.isSearchFocused == true
            let fromTable = self.rootView?.isTableFocused == true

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
            case kVK_DownArrow where fromSearch:
                vm.moveSelection(delta: 1)
                return nil
            case kVK_UpArrow where fromSearch:
                vm.moveSelection(delta: -1)
                return nil
            case kVK_Tab where mods == .control || mods == [.control, .shift]:
                vm.cycleFilter(reverse: mods.contains(.shift))
                return nil
            case kVK_Escape:
                vm.handleEscape()
                return nil
            case kVK_Return where fromSearch || fromTable,
                 kVK_ANSI_KeypadEnter where fromSearch || fromTable:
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
            case kVK_Space where fromSearch && mods.isEmpty && vm.query.isEmpty:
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
            case kVK_Delete where fromTable && mods == .command:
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
