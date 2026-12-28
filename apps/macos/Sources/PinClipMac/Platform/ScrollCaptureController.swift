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
    private let previewMetaLabel = CaptureHudLabel(
        font: .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium),
        color: DesignTokens.Theme.Capture.secondary.dark,
        alignment: .center
    )
    private let controlPanel: NSPanel

    private let captureRow = NSView()
    private let statusIconView = NSImageView()
    private let sizeLabel = CaptureHudLabel(
        font: .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold),
        color: DesignTokens.Theme.Text.onAccent.dark,
        alignment: .left
    )
    private let hintLabel = CaptureHudLabel(
        font: .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .regular),
        color: DesignTokens.Theme.Capture.muted.dark,
        alignment: .left
    )
    private let leftDivider = CaptureHudMetrics.makeDivider()
    private let autoScrollButton: CaptureHudButton
    private let rightDivider = CaptureHudMetrics.makeDivider()
    private let pinButton: CaptureHudButton
    private let saveButton: CaptureHudButton
    private let copyButton: CaptureHudButton
    private let cancelButton: CaptureHudButton

    private let retryRow = NSView()
    private let retryWarnIcon = NSImageView()
    private let retryLabel = CaptureHudLabel(
        font: .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium),
        color: DesignTokens.Theme.Capture.warning.dark,
        alignment: .left
    )
    private let retryDivider = CaptureHudMetrics.makeDivider()
    private let retryButton: CaptureHudButton
    private let saveAsButton: CaptureHudButton
    private let discardButton: CaptureHudButton

    private let partialConfirmRow = NSView()
    private let partialWarnIcon = NSImageView()
    private let partialConfirmLabel = CaptureHudLabel(
        font: .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium),
        color: DesignTokens.Theme.Capture.warning.dark,
        alignment: .left
    )
    private let partialDivider = CaptureHudMetrics.makeDivider()
    private let continueAdjustButton: CaptureHudButton
    private let exportPartialButton: CaptureHudButton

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

        self.autoScrollButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.autoOn),
            symbol: PinClipIcons.scrollCapture,
            style: .subtle,
            tooltip: locale.str(L10n.Scroll.autoTooltip)
        )
        self.pinButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.finishPin),
            symbol: PinClipIcons.pin,
            style: .subtle,
            tooltip: locale.str(L10n.Scroll.finishPin)
        )
        self.saveButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.finishSave),
            symbol: PinClipIcons.save,
            style: .subtle,
            tooltip: locale.str(L10n.Scroll.finishSave)
        )
        self.copyButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.finishCopy),
            symbol: PinClipIcons.copy,
            style: .success,
            tooltip: "\(locale.str(L10n.Scroll.finishCopy)) (↩)"
        )
        self.cancelButton = CaptureHudButton(
            symbol: "xmark",
            style: .dangerGhost,
            iconOnly: true,
            tooltip: locale.str(L10n.Scroll.cancel)
        )
        self.retryButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.retry),
            style: .success
        )
        self.saveAsButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.saveAs),
            symbol: PinClipIcons.save,
            style: .subtle,
            tooltip: locale.str(L10n.Scroll.saveAs)
        )
        self.discardButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.discard),
            style: .dangerSubtle
        )
        self.continueAdjustButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.continueAdjust),
            style: .subtle
        )
        self.exportPartialButton = CaptureHudButton(
            title: locale.str(L10n.Scroll.exportPartialBtn),
            style: .success
        )

        // 1. Click-through emerald outer frame 3pt outside the captured region
        let pad: CGFloat = CaptureHudMetrics.frameOutset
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
        fPanel.isReleasedWhenClosed = false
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
        let previewW: CGFloat = 152
        let previewH: CGFloat = min(380, max(200, outerRect.height))
        let sideGap = CaptureHudMetrics.frameOutset + CaptureHudMetrics.panelGapFromFrame // 10pt outside border
        let edgeInset = CaptureHudMetrics.screenEdgeInset
        let previewOriginX: CGFloat?
        if appKitRect.maxX + sideGap + previewW <= screenFrame.maxX - edgeInset {
            previewOriginX = round(appKitRect.maxX + sideGap)
        } else if appKitRect.minX - sideGap - previewW >= screenFrame.minX + edgeInset {
            previewOriginX = round(appKitRect.minX - sideGap - previewW)
        } else {
            previewOriginX = nil
        }

        if let px = previewOriginX {
            let alignedTopY = outerRect.maxY - previewH
            let py = round(max(screenFrame.minY + edgeInset, min(alignedTopY, screenFrame.maxY - previewH - edgeInset)))
            let pPanel = NSPanel(
                contentRect: NSRect(x: px, y: py, width: previewW, height: previewH),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            pPanel.level = .floating
            pPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            pPanel.hidesOnDeactivate = false
            pPanel.isReleasedWhenClosed = false
            pPanel.backgroundColor = .clear
            pPanel.isOpaque = false
            pPanel.hasShadow = true
            self.previewPanel = pPanel
        } else {
            self.previewPanel = nil
        }

        // 3. Floating control bar
        let initialBarW: CGFloat = min(584, max(360, screenFrame.width - edgeInset * 2))
        let cPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: initialBarW, height: CaptureHudMetrics.barHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cPanel.level = .statusBar
        cPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        cPanel.hidesOnDeactivate = false
        cPanel.isReleasedWhenClosed = false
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
        let host = CaptureHudMetrics.makeSurfaceHost(width: panel.frame.width, height: panel.frame.height)
        panel.contentView = host

        let inset = CaptureHudMetrics.outerPadding // 8pt top / left / right
        let footerH: CGFloat = 28
        let imgBox = NSView(frame: NSRect(
            x: inset,
            y: footerH,
            width: host.bounds.width - inset * 2,
            height: host.bounds.height - footerH - inset
        ))
        imgBox.wantsLayer = true
        imgBox.layer?.cornerRadius = DesignTokens.Radius.captureButton
        imgBox.layer?.cornerCurve = .continuous
        imgBox.layer?.backgroundColor = Palette.preview.dark.cgColor
        imgBox.layer?.masksToBounds = true
        host.addSubview(imgBox)

        previewImageView.frame = imgBox.bounds
        previewImageView.autoresizingMask = [.width, .height]
        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.imageAlignment = .alignCenter
        imgBox.addSubview(previewImageView)

        previewMetaLabel.frame = NSRect(x: inset, y: 5, width: host.bounds.width - inset * 2, height: 18)
        host.addSubview(previewMetaLabel)
    }

    private func setupControlBar() {
        let host = CaptureHudMetrics.makeSurfaceHost(width: 584)
        controlPanel.contentView = host

        // Normal capture row
        captureRow.frame = host.bounds
        captureRow.autoresizingMask = [.width, .height]
        host.addSubview(captureRow)

        statusIconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        captureRow.addSubview(statusIconView)
        captureRow.addSubview(sizeLabel)
        captureRow.addSubview(hintLabel)
        captureRow.addSubview(leftDivider)

        autoScrollButton.target = self
        autoScrollButton.action = #selector(tapAutoScroll)
        captureRow.addSubview(autoScrollButton)

        captureRow.addSubview(rightDivider)

        pinButton.target = self
        pinButton.action = #selector(tapPin)
        captureRow.addSubview(pinButton)

        saveButton.target = self
        saveButton.action = #selector(tapSave)
        captureRow.addSubview(saveButton)

        copyButton.target = self
        copyButton.action = #selector(tapCopy)
        captureRow.addSubview(copyButton)

        cancelButton.target = self
        cancelButton.action = #selector(tapCancel)
        captureRow.addSubview(cancelButton)

        // Export retry row
        retryRow.frame = host.bounds
        retryRow.autoresizingMask = [.width, .height]
        retryRow.isHidden = true
        host.addSubview(retryRow)

        retryWarnIcon.image = NSImage(systemSymbolName: PinClipIcons.scrollWarning, accessibilityDescription: nil)
        retryWarnIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        retryWarnIcon.contentTintColor = Palette.warning.dark
        retryRow.addSubview(retryWarnIcon)
        retryRow.addSubview(retryLabel)
        retryRow.addSubview(retryDivider)

        retryButton.target = self
        retryButton.action = #selector(tapRetryExport)
        retryRow.addSubview(retryButton)

        saveAsButton.target = self
        saveAsButton.action = #selector(tapSaveAs)
        retryRow.addSubview(saveAsButton)

        discardButton.target = self
        discardButton.action = #selector(tapDiscard)
        retryRow.addSubview(discardButton)

        // Partial export confirmation row (P1-3)
        partialConfirmRow.frame = host.bounds
        partialConfirmRow.autoresizingMask = [.width, .height]
        partialConfirmRow.isHidden = true
        host.addSubview(partialConfirmRow)

        partialWarnIcon.image = NSImage(systemSymbolName: PinClipIcons.scrollWarning, accessibilityDescription: nil)
        partialWarnIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        partialWarnIcon.contentTintColor = Palette.warning.dark
        partialConfirmRow.addSubview(partialWarnIcon)

        partialConfirmLabel.stringValue = locale.str(L10n.Scroll.confirmPartialHint)
        partialConfirmRow.addSubview(partialConfirmLabel)
        partialConfirmRow.addSubview(partialDivider)

        continueAdjustButton.target = self
        continueAdjustButton.action = #selector(tapContinueAdjust)
        partialConfirmRow.addSubview(continueAdjustButton)

        exportPartialButton.target = self
        exportPartialButton.action = #selector(tapExportPartial)
        partialConfirmRow.addSubview(exportPartialButton)
    }

    private func layoutControlBar() {
        let maxBarW = max(320, screenFrame.width - CaptureHudMetrics.screenEdgeInset * 2)
        let y = CaptureHudMetrics.controlY
        let h = CaptureHudMetrics.controlHeight
        let gap = CaptureHudMetrics.itemGap
        let divGap = CaptureHudMetrics.dividerGap
        let iconY = (CaptureHudMetrics.barHeight - 14) / 2

        if stateMachine.snapshot.phase == .exportRetry {
            let retryW = retryButton.idealWidth
            let saveAsW = saveAsButton.idealWidth
            let discardW = discardButton.idealWidth
            let buttonsBlockW = retryW + gap + saveAsW + gap + discardW
            let leadX = CaptureHudMetrics.opticalLeadingPadding
            let labelX = leadX + 14 + gap
            let fixedNonLabelW = labelX + divGap + 1 + divGap + buttonsBlockW + CaptureHudMetrics.outerPadding
            let maxLabelW = max(80, min(240, maxBarW - fixedNonLabelW))
            let labelW = min(maxLabelW, max(80, retryLabel.idealWidth))
            let totalW = min(maxBarW, fixedNonLabelW + labelW)
            let resolvedLabelW = max(60, totalW - fixedNonLabelW)

            retryWarnIcon.frame = NSRect(x: leadX, y: iconY, width: 14, height: 14)
            retryLabel.frame = NSRect(x: labelX, y: y, width: resolvedLabelW, height: h)
            var x = labelX + resolvedLabelW + divGap
            retryDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
            x += 1 + divGap
            retryButton.frame = NSRect(x: x, y: y, width: retryW, height: h)
            x += retryW + gap
            saveAsButton.frame = NSRect(x: x, y: y, width: saveAsW, height: h)
            x += saveAsW + gap
            discardButton.frame = NSRect(x: x, y: y, width: discardW, height: h)

            positionControlPanel(width: totalW)
            return
        }

        if stateMachine.snapshot.pendingPartialConfirmation {
            let keepW = continueAdjustButton.idealWidth
            let exportW = exportPartialButton.idealWidth
            let buttonsBlockW = keepW + gap + exportW
            let leadX = CaptureHudMetrics.opticalLeadingPadding
            let labelX = leadX + 14 + gap
            let fixedNonLabelW = labelX + divGap + 1 + divGap + buttonsBlockW + CaptureHudMetrics.outerPadding
            let maxLabelW = max(80, min(260, maxBarW - fixedNonLabelW))
            let labelW = min(maxLabelW, max(80, partialConfirmLabel.idealWidth))
            let totalW = min(maxBarW, fixedNonLabelW + labelW)
            let resolvedLabelW = max(60, totalW - fixedNonLabelW)

            partialWarnIcon.frame = NSRect(x: leadX, y: iconY, width: 14, height: 14)
            partialConfirmLabel.frame = NSRect(x: labelX, y: y, width: resolvedLabelW, height: h)
            var x = labelX + resolvedLabelW + divGap
            partialDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
            x += 1 + divGap
            continueAdjustButton.frame = NSRect(x: x, y: y, width: keepW, height: h)
            x += keepW + gap
            exportPartialButton.frame = NSRect(x: x, y: y, width: exportW, height: h)

            positionControlPanel(width: totalW)
            return
        }

        // Measure full mode first; degrade gracefully to compact icon-only pills on very narrow displays.
        autoScrollButton.iconOnly = false
        pinButton.iconOnly = false
        saveButton.iconOnly = false

        let sizeW = max(62, sizeLabel.idealWidth)
        let fullAutoW = autoScrollButton.idealWidth
        let fullPinW = pinButton.idealWidth
        let fullSaveW = saveButton.idealWidth
        let copyW = copyButton.idealWidth
        let cancelW = cancelButton.idealWidth

        let leadX = CaptureHudMetrics.opticalLeadingPadding
        let fixedWithoutHint =
            leadX + 14 + gap + sizeW
            + divGap + 1 + divGap
            + fullAutoW
            + divGap + 1 + divGap
            + fullPinW + gap + fullSaveW + gap + copyW + gap + cancelW
            + CaptureHudMetrics.outerPadding

        let availableForHint = maxBarW - fixedWithoutHint - DesignTokens.Space.s2
        let useCompact = availableForHint < 72
        let showHint = !useCompact

        hintLabel.isHidden = !showHint
        autoScrollButton.iconOnly = useCompact
        pinButton.iconOnly = useCompact
        saveButton.iconOnly = useCompact

        let autoW = autoScrollButton.idealWidth
        let pinW = pinButton.idealWidth
        let saveW = saveButton.idealWidth

        var x = leadX
        statusIconView.frame = NSRect(x: x, y: iconY, width: 14, height: 14)
        x += 14 + gap

        sizeLabel.frame = NSRect(x: x, y: y, width: sizeW, height: h)
        x += sizeW

        if showHint {
            x += DesignTokens.Space.s2
            let desiredHintW = min(220, max(72, hintLabel.idealWidth))
            let hintW = min(desiredHintW, max(72, availableForHint))
            hintLabel.frame = NSRect(x: x, y: y, width: hintW, height: h)
            x += hintW
        }

        x += divGap
        leftDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
        x += 1 + divGap

        autoScrollButton.frame = NSRect(x: x, y: y, width: autoW, height: h)
        x += autoW + divGap

        rightDivider.frame = NSRect(x: x, y: CaptureHudMetrics.dividerY, width: 1, height: CaptureHudMetrics.dividerHeight)
        x += 1 + divGap

        pinButton.frame = NSRect(x: x, y: y, width: pinW, height: h)
        x += pinW + gap

        saveButton.frame = NSRect(x: x, y: y, width: saveW, height: h)
        x += saveW + gap

        copyButton.frame = NSRect(x: x, y: y, width: copyW, height: h)
        x += copyW + gap

        cancelButton.frame = NSRect(x: x, y: y, width: cancelW, height: h)
        x += cancelW + CaptureHudMetrics.outerPadding

        positionControlPanel(width: min(x, maxBarW))
    }

    private func positionControlPanel(width: CGFloat) {
        let frame = CaptureHudMetrics.controlBarFrame(width: width, appKitRect: appKitRect, screenFrame: screenFrame)
        if controlPanel.frame != frame {
            controlPanel.setFrame(frame, display: true)
        }
        if let bounds = controlPanel.contentView?.bounds {
            if captureRow.frame != bounds { captureRow.frame = bounds }
            if retryRow.frame != bounds { retryRow.frame = bounds }
            if partialConfirmRow.frame != bounds { partialConfirmRow.frame = bounds }
        }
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
            continueAdjustButton.pillTitle = locale.str(interrupted ? L10n.Scroll.back : L10n.Scroll.continueAdjust)
            layoutControlBar()
            return
        }

        autoScrollButton.isEnabled = stateMachine.canAutoScroll
        autoScrollButton.style = state.autoScrollEnabled ? .active : .subtle
        autoScrollButton.pillTitle = state.autoScrollEnabled ? locale.str(L10n.Scroll.autoStop) : locale.str(L10n.Scroll.autoOn)

        let canExport = stateMachine.canExport
        copyButton.isEnabled = canExport
        copyButton.pillTitle = locale.str(L10n.Scroll.finishCopy)
        saveButton.isEnabled = canExport
        pinButton.isEnabled = canExport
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
