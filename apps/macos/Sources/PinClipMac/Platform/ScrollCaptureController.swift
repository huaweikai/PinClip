import AppKit
import Carbon
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import UniformTypeIdentifiers

final class MacAppScrollExporter: ScrollResultExporter {
    private let client: PinClipClient
    private let onPin: (String) -> Bool

    private let isChinese: Bool

    init(client: PinClipClient, isChinese: Bool, onPin: @escaping (String) -> Bool) {
        self.client = client
        self.onPin = onPin
        self.isChinese = isChinese
    }

    func copyPng(at path: String) throws {
        try client.copyImageFileToClipboard(path)
    }

    func savePngToDesktop(at path: String) throws -> String {
        try client.saveImageFileToDesktop(path)
    }

    func pinPng(at path: String, width: UInt32, height: UInt32) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            throw PinClipCoreError.message(L10n.Scroll.fileUnavailable.resolve(isChinese: isChinese))
        }
        var opened = false
        let openBlock = { [onPin] in opened = onPin(path) }
        if Thread.isMainThread {
            openBlock()
        } else {
            DispatchQueue.main.sync(execute: openBlock)
        }
        if !opened {
            throw PinClipCoreError.message(L10n.Scroll.pinFailed.resolve(isChinese: isChinese))
        }
    }

    /// Atomically copies `srcPath` over `dstPath` via a sibling temp file in the destination directory.
    /// Rejects identical source/destination paths and preserves existing destination files on error (P1-4b).
    static func atomicCopyOverwrite(from srcPath: String, to dstPath: String, isChinese: Bool = false) throws {
        let srcURL = URL(fileURLWithPath: srcPath).standardizedFileURL.resolvingSymlinksInPath()
        let dstURL = URL(fileURLWithPath: dstPath).standardizedFileURL.resolvingSymlinksInPath()
        guard srcURL.path != dstURL.path else {
            throw PinClipCoreError.message(L10n.Scroll.sameDestination.resolve(isChinese: isChinese))
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: srcURL.path) else {
            throw PinClipCoreError.message(L10n.Scroll.fileUnavailable.resolve(isChinese: isChinese))
        }
        let dirURL = dstURL.deletingLastPathComponent()
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let tempURL = dirURL.appendingPathComponent(".pinclip_save_\(UUID().uuidString).tmp")
        do {
            try fm.copyItem(at: srcURL, to: tempURL)
            if fm.fileExists(atPath: dstURL.path) {
                _ = try fm.replaceItemAt(dstURL, withItemAt: tempURL, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: tempURL, to: dstURL)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    func savePngAs(from path: String) throws -> String? {
        var chosenPath: String?
        var copyError: Error?
        let runPanel = { [isChinese] in
            ThemeLocaleService.activateApp()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "PinClip_Scroll.png"
            if panel.runModal() == .OK, let url = panel.url {
                do {
                    try Self.atomicCopyOverwrite(from: path, to: url.path, isChinese: isChinese)
                    chosenPath = url.path
                } catch {
                    copyError = error
                }
            }
        }
        if Thread.isMainThread {
            runPanel()
        } else {
            DispatchQueue.main.sync(execute: runPanel)
        }
        if let copyError { throw copyError }
        return chosenPath
    }

    func deleteTempFile(at path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private final class MacScrollWheelDriver: ScrollWheelDriver {
    private let screenFrame: NSRect

    init(screenFrame: NSRect) {
        self.screenFrame = screenFrame
    }

    func currentCursorQuartz() -> CGPoint {
        let mouseAppKit = NSEvent.mouseLocation
        let primaryH = NSScreen.screens.first?.frame.height ?? screenFrame.height
        return CGPoint(x: mouseAppKit.x, y: primaryH - mouseAppKit.y)
    }

    func warpCursorQuartz(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
    }

    func sendVerticalScroll(pixels: Int32) {
        if let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: pixels,
            wheel2: 0,
            wheel3: 0
        ) {
            ev.post(tap: .cghidEventTap)
        }
    }
}

/// Pure-AppKit + ScreenCaptureKit click-through Scrolling Screenshot HUD (macOS 13.0+).
/// Backed by `ScrollCaptureStateMachine`:
/// - `hidesOnDeactivate = false` on all 3 panels so focusing another app to scroll never hides controls
/// - Waits for confirmed first frame before enabling Auto-Scroll / Export / Return
/// - Pauses immediately on `too_fast`, error, or target display loss (never falls back to another display)
/// - Preserves generated PNG on export failure with Retry / Save As / Discard
final class ScrollCaptureController: NSObject, SCStreamOutput, SCStreamDelegate {
    private typealias Palette = DesignTokens.Theme.Capture
    private let stateMachine: ScrollCaptureStateMachine
    private let locale: ThemeLocaleService
    private let displayID: CGDirectDisplayID
    private let screenFrame: NSRect
    private let appKitRect: NSRect
    private let quartzRect: CGRect
    private let backingScale: CGFloat
    private let onExportSucceededToast: (String, NSRect) -> Void
    private let onNoticeToast: (String, NSRect) -> Void
    private let onClose: () -> Void

    private let framePanel: NSPanel
    private let previewPanel: NSPanel?
    private let previewImageView = NSImageView()
    private let previewMetaLabel = NSTextField(labelWithString: "")
    private let controlPanel: NSPanel

    private let captureRow = NSView()
    private let statusIconView = NSImageView()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let leftDivider = NSView()
    private let autoScrollButton = NSButton()
    private let rightDivider = NSView()
    private let pinButton = NSButton()
    private let saveButton = NSButton()
    private let copyButton = NSButton()
    private let cancelButton = NSButton()

    private let retryRow = NSView()
    private let retryLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton()
    private let saveAsButton = NSButton()
    private let discardButton = NSButton()

    private let partialConfirmRow = NSView()
    private let partialConfirmLabel = NSTextField(labelWithString: "")
    private let continueAdjustButton = NSButton()
    private let exportPartialButton = NSButton()

    private static let sampleQueueKey = DispatchSpecificKey<Bool>()
    private let sampleQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.pinclip.scroll.samples")
        q.setSpecific(key: ScrollCaptureController.sampleQueueKey, value: true)
        return q
    }()
    private let stopLock = NSLock()
    private var stream: SCStream?
    private var isStreamStopped = false
    private var isSettlingForFinish = false
    private var settleObservedFrame = false
    private var settleObservedTooFast = false
    private var settleObservedError: String?
    private var lastValidFrameAt = Date()
    private var didClose = false
    private var autoTimer: Timer?
    private var watchdogTimer: Timer?
    private var keyMonitor: Any?
    private var lastRenderedPreviewB64: String?

    var isExportLocked: Bool { stateMachine.isExportLocked }

    init(
        client: PinClipClient,
        exporter: ScrollResultExporter,
        locale: ThemeLocaleService,
        displayID: CGDirectDisplayID,
        screenFrame: NSRect,
        appKitRect: NSRect,
        quartzRect: CGRect,
        backingScale: CGFloat,
        onExportSucceededToast: @escaping (String, NSRect) -> Void,
        onNoticeToast: @escaping (String, NSRect) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.locale = locale
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.appKitRect = appKitRect
        self.quartzRect = quartzRect
        self.backingScale = max(1.0, backingScale)
        self.onExportSucceededToast = onExportSucceededToast
        self.onNoticeToast = onNoticeToast
        self.onClose = onClose

        let pxW = UInt32(max(48, Int(round(quartzRect.width * self.backingScale))))
        let pxH = UInt32(max(48, Int(round(quartzRect.height * self.backingScale))))
        let anchor = CGPoint(x: quartzRect.midX, y: quartzRect.midY)
        self.stateMachine = ScrollCaptureStateMachine(
            backend: PinClipScrollBackend(client: client),
            wheel: MacScrollWheelDriver(screenFrame: screenFrame),
            exporter: exporter,
            viewportWidth: pxW,
            viewportHeight: pxH,
            anchorQuartz: anchor,
            isChinese: locale.isChinese
        )

        // 1. Click-through emerald outer frame 3pt outside the captured region
        let pad: CGFloat = 3
        let outerRect = appKitRect.insetBy(dx: -pad, dy: -pad)
        let fPanel = NSPanel(
            contentRect: outerRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        fPanel.level = .floating
        fPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        fPanel.hidesOnDeactivate = false
        fPanel.backgroundColor = .clear
        fPanel.isOpaque = false
        fPanel.hasShadow = false
        fPanel.ignoresMouseEvents = true

        let borderView = NSView(frame: NSRect(origin: .zero, size: outerRect.size))
        borderView.wantsLayer = true
        borderView.layer?.borderWidth = 2
        borderView.layer?.cornerRadius = DesignTokens.Radius.captureFrame
        borderView.layer?.borderColor = Palette.success.dark.cgColor
        fPanel.contentView = borderView
        self.framePanel = fPanel

        // 2. Side live preview panel (only shown when space allows outside capture rect)
        let previewW: CGFloat = 148
        let previewH: CGFloat = min(380, max(200, appKitRect.height))
        let previewOriginX: CGFloat?
        if appKitRect.maxX + 14 + previewW <= screenFrame.maxX - 8 {
            previewOriginX = appKitRect.maxX + 14
        } else if appKitRect.minX - 14 - previewW >= screenFrame.minX + 8 {
            previewOriginX = appKitRect.minX - 14 - previewW
        } else {
            previewOriginX = nil
        }

        if let px = previewOriginX {
            let py = max(screenFrame.minY + 12, min(appKitRect.maxY - previewH, screenFrame.maxY - previewH - 12))
            let pPanel = NSPanel(
                contentRect: NSRect(x: px, y: py, width: previewW, height: previewH),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            pPanel.level = .floating
            pPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            pPanel.hidesOnDeactivate = false
            pPanel.backgroundColor = .clear
            pPanel.isOpaque = false
            pPanel.hasShadow = true
            self.previewPanel = pPanel
        } else {
            self.previewPanel = nil
        }

        // 3. Floating control bar
        let initialBarW: CGFloat = min(584, max(360, screenFrame.width - 16))
        let cPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: initialBarW, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cPanel.level = .statusBar
        cPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        cPanel.hidesOnDeactivate = false
        cPanel.backgroundColor = .clear
        cPanel.isOpaque = false
        cPanel.hasShadow = true
        self.controlPanel = cPanel

        super.init()

        setupPreviewPanel()
        setupControlBar()
        syncUIFromState()
    }

    deinit {
        closeAndCleanup(force: true)
    }

    func show() {
        framePanel.orderFrontRegardless()
        previewPanel?.orderFrontRegardless()
        controlPanel.orderFrontRegardless()
        installKeyMonitor()
        startWatchdogTimer()
        startCapturePipeline()
    }

    private func startWatchdogTimer() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, !self.didClose else { return }
            self.stopLock.lock()
            let elapsed = Date().timeIntervalSince(self.lastValidFrameAt)
            self.stopLock.unlock()
            self.stateMachine.checkNoFrameTimeout(elapsedSecondsSinceLastFrame: elapsed)
            if self.stateMachine.shouldReleaseCapturer {
                self.stopStreamAsync()
                self.watchdogTimer?.invalidate()
            }
            if !self.stateMachine.snapshot.autoScrollEnabled {
                self.stopAutoTimer()
            }
            self.syncUIFromState()
        }
    }

    func closeAndCleanup(force: Bool = false) {
        guard !didClose else { return }
        if !stateMachine.tryCancelOrDiscard(force: force) {
            return
        }
        didClose = true
        stopAutoTimer()
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        stopStreamAndDrain(waitForDrain: force)
        previewImageView.image = nil
        framePanel.orderOut(nil)
        previewPanel?.orderOut(nil)
        controlPanel.orderOut(nil)
        framePanel.close()
        previewPanel?.close()
        controlPanel.close()
        onClose()
    }

    private func stopStreamAndDrain(waitForDrain: Bool) {
        stopLock.lock()
        isStreamStopped = true
        isSettlingForFinish = false
        let active = stream
        stream = nil
        stopLock.unlock()
        if let active {
            if waitForDrain {
                let sem = DispatchSemaphore(value: 0)
                active.stopCapture { _ in sem.signal() }
                _ = sem.wait(timeout: .now() + 1.5)
            } else {
                active.stopCapture { _ in }
            }
        }
        if waitForDrain && DispatchQueue.getSpecific(key: Self.sampleQueueKey) == nil {
            sampleQueue.sync {}
        }
    }

    private func stopStreamAsync() {
        stopStreamAndDrain(waitForDrain: false)
    }

    private func setupPreviewPanel() {
        guard let panel = previewPanel else { return }
        let host = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        host.wantsLayer = true
        host.layer?.backgroundColor = Palette.surface.dark.cgColor
        host.layer?.cornerRadius = DesignTokens.Radius.capturePanel
        host.layer?.cornerCurve = .continuous
        host.layer?.borderWidth = 1
        host.layer?.borderColor = Palette.border.dark.cgColor
        panel.contentView = host

        let imgBox = NSView(frame: NSRect(x: 6, y: 26, width: host.bounds.width - 12, height: host.bounds.height - 32))
        imgBox.wantsLayer = true
        imgBox.layer?.cornerRadius = DesignTokens.Radius.captureButton
        imgBox.layer?.backgroundColor = Palette.preview.dark.cgColor
        imgBox.layer?.masksToBounds = true
        host.addSubview(imgBox)

        previewImageView.frame = imgBox.bounds
        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.imageAlignment = .alignCenter
        imgBox.addSubview(previewImageView)

        previewMetaLabel.font = .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .regular)
        previewMetaLabel.textColor = Palette.secondary.dark
        previewMetaLabel.alignment = .center
        previewMetaLabel.frame = NSRect(x: 6, y: 6, width: host.bounds.width - 12, height: 15)
        host.addSubview(previewMetaLabel)
    }

    private func setupControlBar() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 584, height: 38))
        host.wantsLayer = true
        host.layer?.backgroundColor = Palette.surface.dark.cgColor
        host.layer?.cornerRadius = DesignTokens.Radius.capturePanel
        host.layer?.cornerCurve = .continuous
        host.layer?.borderWidth = 1
        host.layer?.borderColor = Palette.border.dark.cgColor
        controlPanel.contentView = host

        // Normal capture row
        captureRow.frame = host.bounds
        captureRow.autoresizingMask = [.width, .height]
        host.addSubview(captureRow)

        statusIconView.frame = NSRect(x: 10, y: 12, width: 14, height: 14)
        statusIconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        captureRow.addSubview(statusIconView)

        sizeLabel.font = .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)
        sizeLabel.textColor = DesignTokens.Theme.Text.onAccent.dark
        captureRow.addSubview(sizeLabel)

        hintLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .regular)
        hintLabel.lineBreakMode = .byTruncatingTail
        captureRow.addSubview(hintLabel)

        configureDivider(leftDivider)
        captureRow.addSubview(leftDivider)

        configureOptionPill(
            autoScrollButton,
            title: locale.str(L10n.Scroll.autoOn),
            symbol: PinClipIcons.scrollCapture,
            tooltip: locale.str(L10n.Scroll.autoTooltip),
            action: #selector(tapAutoScroll)
        )
        captureRow.addSubview(autoScrollButton)

        configureDivider(rightDivider)
        captureRow.addSubview(rightDivider)

        configureOptionPill(
            pinButton,
            title: locale.str(L10n.Scroll.finishPin),
            symbol: PinClipIcons.pin,
            tooltip: locale.str(L10n.Scroll.finishPin),
            action: #selector(tapPin)
        )
        captureRow.addSubview(pinButton)

        configureOptionPill(
            saveButton,
            title: locale.str(L10n.Scroll.finishSave),
            symbol: PinClipIcons.save,
            tooltip: locale.str(L10n.Scroll.finishSave),
            action: #selector(tapSave)
        )
        captureRow.addSubview(saveButton)

        copyButton.isBordered = false
        copyButton.bezelStyle = .regularSquare
        copyButton.wantsLayer = true
        copyButton.layer?.cornerRadius = DesignTokens.Radius.captureButton
        copyButton.layer?.backgroundColor = Palette.success.dark.cgColor
        copyButton.toolTip = "\(locale.str(L10n.Scroll.finishCopy)) (↩)"
        copyButton.target = self
        copyButton.action = #selector(tapCopy)
        captureRow.addSubview(copyButton)

        cancelButton.isBordered = false
        cancelButton.bezelStyle = .regularSquare
        cancelButton.image = NSImage(systemSymbolName: PinClipIcons.dismiss, accessibilityDescription: locale.str(L10n.Scroll.cancel))
        cancelButton.contentTintColor = Palette.alert.dark
        cancelButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        cancelButton.toolTip = locale.str(L10n.Scroll.cancel)
        cancelButton.target = self
        cancelButton.action = #selector(tapCancel)
        captureRow.addSubview(cancelButton)

        // Export retry row
        retryRow.frame = host.bounds
        retryRow.autoresizingMask = [.width, .height]
        retryRow.isHidden = true
        host.addSubview(retryRow)

        let warnIcon = NSImageView(frame: NSRect(x: 10, y: 12, width: 14, height: 14))
        warnIcon.image = NSImage(systemSymbolName: PinClipIcons.scrollWarning, accessibilityDescription: nil)
        warnIcon.contentTintColor = Palette.warning.dark
        retryRow.addSubview(warnIcon)

        retryLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium)
        retryLabel.textColor = Palette.warning.dark
        retryLabel.lineBreakMode = .byTruncatingTail
        retryLabel.frame = NSRect(x: 30, y: 11, width: 224, height: 16)
        retryRow.addSubview(retryLabel)

        retryButton.frame = NSRect(x: 260, y: 6, width: 64, height: 26)
        retryButton.isBordered = false
        retryButton.bezelStyle = .regularSquare
        retryButton.wantsLayer = true
        retryButton.layer?.cornerRadius = DesignTokens.Radius.captureButton
        retryButton.layer?.backgroundColor = Palette.success.dark.cgColor
        retryButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Scroll.retry),
            attributes: [.foregroundColor: DesignTokens.Theme.Text.onAccent.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
        )
        retryButton.target = self
        retryButton.action = #selector(tapRetryExport)
        retryRow.addSubview(retryButton)

        configureOptionPill(
            saveAsButton,
            title: locale.str(L10n.Scroll.saveAs),
            symbol: PinClipIcons.save,
            tooltip: locale.str(L10n.Scroll.saveAs),
            action: #selector(tapSaveAs)
        )
        saveAsButton.frame = NSRect(x: 330, y: 6, width: 82, height: 26)
        retryRow.addSubview(saveAsButton)

        discardButton.frame = NSRect(x: 418, y: 6, width: 62, height: 26)
        discardButton.isBordered = false
        discardButton.bezelStyle = .regularSquare
        discardButton.wantsLayer = true
        discardButton.layer?.cornerRadius = DesignTokens.Radius.captureButton
        discardButton.layer?.backgroundColor = Palette.control.dark.cgColor
        discardButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Scroll.discard),
            attributes: [.foregroundColor: Palette.alert.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
        )
        discardButton.target = self
        discardButton.action = #selector(tapDiscard)
        retryRow.addSubview(discardButton)

        // Partial export confirmation row (P1-3)
        partialConfirmRow.frame = host.bounds
        partialConfirmRow.autoresizingMask = [.width, .height]
        partialConfirmRow.isHidden = true
        host.addSubview(partialConfirmRow)

        let pWarnIcon = NSImageView(frame: NSRect(x: 10, y: 12, width: 14, height: 14))
        pWarnIcon.image = NSImage(systemSymbolName: PinClipIcons.scrollWarning, accessibilityDescription: nil)
        pWarnIcon.contentTintColor = Palette.warning.dark
        partialConfirmRow.addSubview(pWarnIcon)

        partialConfirmLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium)
        partialConfirmLabel.textColor = Palette.warning.dark
        partialConfirmLabel.lineBreakMode = .byTruncatingTail
        partialConfirmLabel.stringValue = locale.str(L10n.Scroll.confirmPartialHint)
        partialConfirmRow.addSubview(partialConfirmLabel)

        continueAdjustButton.isBordered = false
        continueAdjustButton.bezelStyle = .regularSquare
        continueAdjustButton.wantsLayer = true
        continueAdjustButton.layer?.cornerRadius = DesignTokens.Radius.captureButton
        continueAdjustButton.layer?.backgroundColor = Palette.control.dark.cgColor
        continueAdjustButton.target = self
        continueAdjustButton.action = #selector(tapContinueAdjust)
        partialConfirmRow.addSubview(continueAdjustButton)

        exportPartialButton.isBordered = false
        exportPartialButton.bezelStyle = .regularSquare
        exportPartialButton.wantsLayer = true
        exportPartialButton.layer?.cornerRadius = DesignTokens.Radius.captureButton
        exportPartialButton.layer?.backgroundColor = Palette.success.dark.cgColor
        exportPartialButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Scroll.exportPartialBtn),
            attributes: [.foregroundColor: DesignTokens.Theme.Text.onAccent.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
        )
        exportPartialButton.target = self
        exportPartialButton.action = #selector(tapExportPartial)
        partialConfirmRow.addSubview(exportPartialButton)
    }

    private func configureDivider(_ v: NSView) {
        v.wantsLayer = true
        v.layer?.backgroundColor = Palette.divider.dark.cgColor
    }

    private func configureOptionPill(
        _ btn: NSButton,
        title: String,
        symbol: String,
        tooltip: String,
        action: Selector
    ) {
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = DesignTokens.Radius.captureButton
        btn.layer?.backgroundColor = Palette.control.dark.cgColor
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        btn.imagePosition = .imageLeading
        btn.contentTintColor = Palette.label.dark
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        btn.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.foregroundColor: Palette.label.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
        )
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
    }

    private func layoutControlBar() {
        let maxBarW = max(320, screenFrame.width - 16)
        if stateMachine.snapshot.phase == .exportRetry {
            let w = min(490, maxBarW)
            let discardW: CGFloat = 62
            let saveAsW: CGFloat = 82
            let retryW: CGFloat = 64
            let buttonsTotal = retryW + 6 + saveAsW + 6 + discardW + 8
            let labelX: CGFloat = 30
            let labelW = max(60, w - labelX - buttonsTotal - 6)
            retryLabel.frame = NSRect(x: labelX, y: 11, width: labelW, height: 16)
            var bx = w - buttonsTotal + 2
            retryButton.frame = NSRect(x: bx, y: 6, width: retryW, height: 26)
            bx += retryW + 6
            saveAsButton.frame = NSRect(x: bx, y: 6, width: saveAsW, height: 26)
            bx += saveAsW + 6
            discardButton.frame = NSRect(x: bx, y: 6, width: discardW, height: 26)
            positionControlPanel(width: w)
            return
        }

        if stateMachine.snapshot.pendingPartialConfirmation {
            let w = min(470, maxBarW)
            let exportW: CGFloat = 88
            let keepW: CGFloat = 94
            let buttonsTotal = keepW + 6 + exportW + 8
            let labelX: CGFloat = 30
            let labelW = max(60, w - labelX - buttonsTotal - 6)
            partialConfirmLabel.frame = NSRect(x: labelX, y: 11, width: labelW, height: 16)
            var bx = w - buttonsTotal + 2
            continueAdjustButton.frame = NSRect(x: bx, y: 6, width: keepW, height: 26)
            bx += keepW + 6
            exportPartialButton.frame = NSRect(x: bx, y: 6, width: exportW, height: 26)
            positionControlPanel(width: w)
            return
        }

        let compact = maxBarW < 560
        hintLabel.isHidden = compact

        var x: CGFloat = 10
        statusIconView.frame = NSRect(x: x, y: 12, width: 14, height: 14)
        x += 18
        sizeLabel.frame = NSRect(x: x, y: 11, width: 78, height: 16)
        x += 82
        if !compact {
            hintLabel.frame = NSRect(x: x, y: 11, width: 148, height: 16)
            x += 154
        }
        leftDivider.frame = NSRect(x: x, y: 11, width: 1, height: 16)
        x += 8

        let autoW: CGFloat = compact ? 32 : 82
        autoScrollButton.frame = NSRect(x: x, y: 6, width: autoW, height: 26)
        autoScrollButton.imagePosition = compact ? .imageOnly : .imageLeading
        x += autoW + 6

        rightDivider.frame = NSRect(x: x, y: 11, width: 1, height: 16)
        x += 8

        let pinW: CGFloat = compact ? 30 : 58
        pinButton.frame = NSRect(x: x, y: 6, width: pinW, height: 26)
        pinButton.imagePosition = compact ? .imageOnly : .imageLeading
        x += pinW + 4

        let saveW: CGFloat = compact ? 30 : 58
        saveButton.frame = NSRect(x: x, y: 6, width: saveW, height: 26)
        saveButton.imagePosition = compact ? .imageOnly : .imageLeading
        x += saveW + 4

        let copyW: CGFloat = compact ? 52 : 66
        copyButton.frame = NSRect(x: x, y: 6, width: copyW, height: 26)
        x += copyW + 4

        cancelButton.frame = NSRect(x: x, y: 6, width: 24, height: 26)
        x += 30

        positionControlPanel(width: min(x, maxBarW))
    }

    private func positionControlPanel(width: CGFloat) {
        let height: CGFloat = 38
        var x = round(appKitRect.midX - width / 2)
        x = min(max(screenFrame.minX + 8, x), max(screenFrame.minX + 8, screenFrame.maxX - width - 8))

        let y: CGFloat
        if appKitRect.minY - 12 - height >= screenFrame.minY + 8 {
            y = appKitRect.minY - 12 - height
        } else if appKitRect.maxY + 12 + height <= screenFrame.maxY - 8 {
            y = appKitRect.maxY + 12
        } else {
            y = screenFrame.maxY - height - 16
        }

        controlPanel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func installKeyMonitor() {
        // Local monitor only fires when PinClip itself is active; never intercepts target browser input.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, NSApp.modalWindow == nil else { return event }
            if self.stateMachine.snapshot.phase == .finishing {
                return nil
            }
            switch Int(event.keyCode) {
            case kVK_Escape:
                if self.stateMachine.snapshot.pendingPartialConfirmation {
                    self.tapContinueAdjust()
                } else if self.stateMachine.snapshot.phase == .exportRetry {
                    self.tapDiscard()
                } else {
                    self.tapCancel()
                }
                return nil
            case kVK_Return:
                if !self.stateMachine.snapshot.pendingPartialConfirmation && self.stateMachine.canExport {
                    self.finish(action: .copy)
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    // MARK: - ScreenCaptureKit Streaming Capture

    private func startCapturePipeline() {
        guard stateMachine.start() else {
            syncUIFromState()
            return
        }
        syncUIFromState()

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self else { return }
            guard error == nil, let content else {
                let msg = error?.localizedDescription ?? self.locale.str(L10n.Scroll.failed)
                self.stateMachine.recordCaptureFailure(msg, immediate: true)
                DispatchQueue.main.async {
                    if !self.didClose { self.syncUIFromState() }
                }
                return
            }

            // Never fall back to a different display if the target display disappeared.
            guard let display = content.displays.first(where: { $0.displayID == self.displayID }) else {
                self.stateMachine.recordCaptureFailure(self.locale.str(L10n.Scroll.captureInterrupted), immediate: true)
                DispatchQueue.main.async {
                    if !self.didClose { self.syncUIFromState() }
                }
                return
            }

            let displayFrame = display.frame
            let localRect = CGRect(
                x: self.quartzRect.origin.x - displayFrame.origin.x,
                y: self.quartzRect.origin.y - displayFrame.origin.y,
                width: self.quartzRect.width,
                height: self.quartzRect.height
            )
            let clamped = localRect.intersection(CGRect(origin: .zero, size: displayFrame.size))
            guard !clamped.isNull, clamped.width >= 48, clamped.height >= 48 else {
                self.stateMachine.recordCaptureFailure(self.locale.str(L10n.Scroll.failed), immediate: true)
                DispatchQueue.main.async {
                    if !self.didClose { self.syncUIFromState() }
                }
                return
            }

            let ownPid = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPid }
            let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

            let pixelW = max(48, Int(round(clamped.width * self.backingScale)))
            let pixelH = max(48, Int(round(clamped.height * self.backingScale)))

            let cfg = SCStreamConfiguration()
            cfg.sourceRect = clamped
            cfg.width = pixelW
            cfg.height = pixelH
            cfg.scalesToFit = true
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 12)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false
            cfg.queueDepth = 3

            let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
            } catch {
                self.stateMachine.recordCaptureFailure(error.localizedDescription, immediate: true)
                DispatchQueue.main.async {
                    if !self.didClose { self.syncUIFromState() }
                }
                return
            }

            DispatchQueue.main.async {
                guard !self.didClose, self.stateMachine.shouldContinueSampling else { return }
                self.stopLock.lock()
                self.stream = scStream
                self.stopLock.unlock()
                scStream.startCapture { [weak self] startErr in
                    guard let self, let startErr else { return }
                    self.stateMachine.recordCaptureFailure(startErr.localizedDescription, immediate: true)
                    DispatchQueue.main.async {
                        if !self.didClose { self.syncUIFromState() }
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        stopLock.lock()
        let stopped = isStreamStopped
        let settling = isSettlingForFinish
        stopLock.unlock()
        guard !stopped, (stateMachine.shouldContinueSampling || settling), type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let height = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let stride = UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        let bufferLen = Int(stride) * Int(height)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        let includePreview = (previewPanel != nil) && !settling
        let tick = stateMachine.processFrame(
            bytes: ptr,
            bufferLen: bufferLen,
            width: width,
            height: height,
            stride: stride,
            includePreview: includePreview,
            allowDuringFinishing: settling
        )

        stopLock.lock()
        if tick != nil {
            lastValidFrameAt = Date()
        }
        if settling {
            settleObservedFrame = true
            if let tick {
                if tick.status == "too_fast" {
                    settleObservedTooFast = true
                }
            } else {
                settleObservedError = stateMachine.snapshot.lastErrorMessage ?? locale.str(L10n.Scroll.failed)
            }
        }
        stopLock.unlock()

        var decodedImage: NSImage?
        if includePreview,
           let b64 = tick?.preview_png_b64,
           !b64.isEmpty,
           b64 != lastRenderedPreviewB64,
           let data = Data(base64Encoded: b64) {
            decodedImage = NSImage(data: data)
            lastRenderedPreviewB64 = b64
        }

        if stateMachine.shouldReleaseCapturer {
            stopStreamAsync()
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didClose else { return }
            if let img = decodedImage {
                self.previewImageView.image = img
            }
            if !self.stateMachine.snapshot.autoScrollEnabled {
                self.stopAutoTimer()
            }
            self.syncUIFromState()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stopLock.lock()
        if isSettlingForFinish {
            settleObservedError = error.localizedDescription
        }
        stopLock.unlock()
        stateMachine.recordCaptureFailure(error.localizedDescription, immediate: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didClose else { return }
            self.stopAutoTimer()
            self.syncUIFromState()
        }
    }

    private func syncUIFromState() {
        let state = stateMachine.snapshot
        let dims = "\(state.currentWidth)×\(state.currentHeight)"
        sizeLabel.stringValue = dims
        previewMetaLabel.stringValue = dims

        let isRetry = (state.phase == .exportRetry)
        let isPartialConfirm = !isRetry && state.pendingPartialConfirmation
        captureRow.isHidden = isRetry || isPartialConfirm
        retryRow.isHidden = !isRetry
        partialConfirmRow.isHidden = !isPartialConfirm

        if isRetry {
            if let err = state.lastErrorMessage, !err.isEmpty {
                retryLabel.stringValue = "\(locale.str(L10n.Scroll.exportRetry)) (\(err))"
            } else {
                retryLabel.stringValue = locale.str(L10n.Scroll.exportRetry)
            }
            layoutControlBar()
            return
        }

        if isPartialConfirm {
            let interrupted = stateMachine.shouldReleaseCapturer
            partialConfirmLabel.stringValue = locale.str(interrupted ? L10n.Scroll.confirmInterrupted : L10n.Scroll.confirmPartialHint)
            partialConfirmLabel.toolTip = partialConfirmLabel.stringValue
            continueAdjustButton.attributedTitle = NSAttributedString(
                string: locale.str(interrupted ? L10n.Scroll.back : L10n.Scroll.continueAdjust),
                attributes: [.foregroundColor: DesignTokens.Theme.Text.onAccent.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
            )
            layoutControlBar()
            return
        }

        autoScrollButton.isEnabled = stateMachine.canAutoScroll
        autoScrollButton.alphaValue = stateMachine.canAutoScroll ? 1.0 : 0.4
        autoScrollButton.layer?.backgroundColor = state.autoScrollEnabled
            ? Palette.active.dark.cgColor
            : Palette.control.dark.cgColor
        let autoTitle = state.autoScrollEnabled ? locale.str(L10n.Scroll.autoStop) : locale.str(L10n.Scroll.autoOn)
        autoScrollButton.attributedTitle = NSAttributedString(
            string: autoTitle,
            attributes: [.foregroundColor: DesignTokens.Theme.Text.onAccent.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
        )

        let canExport = stateMachine.canExport
        copyButton.isEnabled = canExport
        copyButton.alphaValue = canExport ? 1.0 : 0.4
        copyButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Scroll.finishCopy),
            attributes: [.foregroundColor: DesignTokens.Theme.Text.onAccent.dark, .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)]
        )
        saveButton.isEnabled = canExport
        saveButton.alphaValue = canExport ? 1.0 : 0.4
        pinButton.isEnabled = canExport
        pinButton.alphaValue = canExport ? 1.0 : 0.4
        cancelButton.isEnabled = (state.phase != .finishing)

        let statusHint: String
        switch state.phase {
        case .preparing:
            statusIconView.image = NSImage(systemSymbolName: PinClipIcons.scrollWait, accessibilityDescription: locale.str(L10n.Scroll.preparing))
            statusIconView.contentTintColor = Palette.muted.dark
            hintLabel.textColor = Palette.muted.dark
            statusHint = locale.str(L10n.Scroll.preparing)

        case .needRollback:
            statusIconView.image = NSImage(systemSymbolName: PinClipIcons.scrollWarning, accessibilityDescription: locale.str(L10n.Scroll.tooFast))
            statusIconView.contentTintColor = Palette.warning.dark
            hintLabel.textColor = Palette.warning.dark
            statusHint = locale.str(L10n.Scroll.tooFast)

        case .limitReached:
            statusIconView.image = NSImage(systemSymbolName: PinClipIcons.scrollLimit, accessibilityDescription: locale.str(L10n.Scroll.limitReached))
            statusIconView.contentTintColor = Palette.limit.dark
            hintLabel.textColor = Palette.limit.dark
            statusHint = locale.str(L10n.Scroll.limitReached)

        case .error:
            let errText = stateMachine.canExport
                ? locale.str(L10n.Scroll.captureInterrupted)
                : (state.lastErrorMessage ?? locale.str(L10n.Scroll.failed))
            statusIconView.image = NSImage(systemSymbolName: PinClipIcons.scrollError, accessibilityDescription: errText)
            statusIconView.contentTintColor = Palette.error.dark
            hintLabel.textColor = Palette.warning.dark
            statusHint = errText

        case .finishing:
            statusIconView.image = NSImage(systemSymbolName: PinClipIcons.scrollWait, accessibilityDescription: locale.str(L10n.Record.saving))
            statusIconView.contentTintColor = Palette.success.dark
            hintLabel.textColor = Palette.muted.dark
            statusHint = locale.str(L10n.Record.saving)

        default:
            statusIconView.image = NSImage(systemSymbolName: PinClipIcons.scrollReady, accessibilityDescription: locale.str(L10n.Scroll.hint))
            statusIconView.contentTintColor = Palette.success.dark
            hintLabel.textColor = Palette.muted.dark
            statusHint = locale.str(L10n.Scroll.hint)
        }
        hintLabel.stringValue = statusHint
        statusIconView.toolTip = statusHint

        layoutControlBar()
    }

    // MARK: - Optional Auto-Scroll

    private func stopAutoTimer() {
        autoTimer?.invalidate()
        autoTimer = nil
    }

    @objc private func tapAutoScroll() {
        let nowEnabled = stateMachine.toggleAutoScroll()
        if nowEnabled {
            stopAutoTimer()
            autoTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
                guard let self else { return }
                if !self.stateMachine.snapshot.autoScrollEnabled {
                    self.stopAutoTimer()
                    self.syncUIFromState()
                    return
                }
                if self.stateMachine.tryStepAutoScroll() {
                    // Measure lack of feedback from the wheel event, not idle time before it.
                    self.stopLock.lock()
                    self.lastValidFrameAt = Date()
                    self.stopLock.unlock()
                }
                if !self.stateMachine.snapshot.autoScrollEnabled {
                    self.stopAutoTimer()
                    self.syncUIFromState()
                }
            }
        } else {
            stopAutoTimer()
        }
        syncUIFromState()
    }

    // MARK: - Finish & Export Retry Actions

    @objc private func tapCopy() { finish(action: .copy) }
    @objc private func tapSave() { finish(action: .save) }
    @objc private func tapPin() { finish(action: .pin) }

    @objc private func tapCancel() {
        closeAndCleanup(force: false)
    }

    @objc private func tapRetryExport() {
        let outcome = stateMachine.retryPendingExport()
        handleExportOutcome(outcome, action: stateMachine.snapshot.pendingAction)
    }

    @objc private func tapSaveAs() {
        let outcome = stateMachine.retryPendingExport(saveAs: true)
        handleExportOutcome(outcome, action: .save)
    }

    @objc private func tapDiscard() {
        closeAndCleanup(force: true)
    }

    @objc private func tapContinueAdjust() {
        stateMachine.dismissPartialConfirmation()
        syncUIFromState()
    }

    @objc private func tapExportPartial() {
        finish(action: stateMachine.snapshot.pendingAction, allowPartialExport: true)
    }

    private func finish(action: ScrollFinishAction, allowPartialExport: Bool = false) {
        let decision = stateMachine.beginFinish(action: action, allowPartialExport: allowPartialExport)
        switch decision {
        case .rejected:
            return
        case .needsPartialConfirmation:
            stopAutoTimer()
            syncUIFromState()
            return
        case .proceed(let sid, let priorPhase, let wasAwaitingPostWheelFrame):
            let wasPartial = allowPartialExport || priorPhase == .needRollback || priorPhase == .error
            stopLock.lock()
            isSettlingForFinish = !allowPartialExport && priorPhase != .limitReached
            settleObservedFrame = false
            settleObservedTooFast = false
            settleObservedError = nil
            stopLock.unlock()
            stopAutoTimer()
            syncUIFromState()

            let frame = screenFrame
            let queue = sampleQueue
            let sm = stateMachine

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                if !allowPartialExport && priorPhase != .limitReached {
                    // Bounded settle window for the last scrolling frame (P1-3).
                    Thread.sleep(forTimeInterval: wasAwaitingPostWheelFrame ? 0.25 : 0.14)
                    // End the observation window on the sample queue itself, so no
                    // frame can slip between draining it and reading the result.
                    let (observedFrame, observedTooFast, observedErr) = queue.sync {
                        self.stopLock.lock()
                        defer { self.stopLock.unlock() }
                        self.isSettlingForFinish = false
                        return (self.settleObservedFrame, self.settleObservedTooFast, self.settleObservedError)
                    }

                    if observedTooFast {
                        sm.abortFinishingForUnreliableFinalFrame(status: .tooFast)
                        DispatchQueue.main.async { self.syncUIFromState() }
                        return
                    }
                    if let observedErr {
                        sm.abortFinishingForUnreliableFinalFrame(status: .failed, error: observedErr)
                        DispatchQueue.main.async { self.syncUIFromState() }
                        return
                    }
                    if wasAwaitingPostWheelFrame && !observedFrame {
                        sm.abortFinishingForUnreliableFinalFrame(status: .timedOut)
                        DispatchQueue.main.async { self.syncUIFromState() }
                        return
                    }
                }

                self.stopStreamAndDrain(waitForDrain: true)
                let outcome = sm.completeFinishAndExport(sessionId: sid, action: action)
                DispatchQueue.main.async {
                    if wasPartial && outcome.completed {
                        self.onNoticeToast(self.locale.str(L10n.Scroll.exportPartial), frame)
                    }
                    self.handleExportOutcome(outcome, action: action)
                }
            }
        }
    }

    private func handleExportOutcome(_ outcome: ScrollCaptureStateMachine.ExportOutcome, action: ScrollFinishAction) {
        let frame = screenFrame
        if outcome.completed {
            if action == .copy {
                onExportSucceededToast(
                    "\(locale.str(L10n.Scroll.copied)) (\(stateMachine.snapshot.currentWidth)×\(stateMachine.snapshot.currentHeight))",
                    frame
                )
            } else if action == .save, let saved = outcome.savedPath {
                let name = URL(fileURLWithPath: saved).lastPathComponent
                onExportSucceededToast("\(locale.str(L10n.Editor.savedPrefix))\(name)", frame)
            }
            closeAndCleanup(force: true)
            return
        }
        syncUIFromState()
    }
}
