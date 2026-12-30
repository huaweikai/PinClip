import AppKit
import Carbon
import QuartzCore
import SwiftUI

final class PinPanelController: NSObject, NSWindowDelegate {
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
