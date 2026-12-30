import AppKit
import Carbon

/// Non-activating top-center Vivid Glass countdown HUD for delayed screenshots (3s / 5s).
/// Clicking the pill or pressing Escape cancels immediately; on completion the panel is ordered out
/// before firing so the countdown chrome never appears in the captured frame.
final class DelayCaptureCountdownController {
    private let panel: NSPanel
    private let numberLabel: CaptureHudLabel
    private var timer: DispatchSourceTimer?
    private var fireWorkItem: DispatchWorkItem?
    private var keyMonitor: Any?
    private var remainingSeconds: Int
    private var isFinished = false
    private let onFire: () -> Void
    private let onCancel: () -> Void

    init(
        seconds: Int,
        locale: ThemeLocaleService,
        canCancelWithEscape: Bool,
        onFire: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.remainingSeconds = max(1, seconds)
        self.onFire = onFire
        self.onCancel = onCancel

        let hintText = locale.str(canCancelWithEscape ? L10n.Capture.delayHint : L10n.Capture.delayClickHint)
        let hintLabel = CaptureHudLabel(
            text: hintText,
            font: .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium),
            color: DesignTokens.Theme.Capture.label.dark
        )
        let numLabel = CaptureHudLabel(
            text: "\(remainingSeconds)",
            font: .monospacedDigitSystemFont(ofSize: 15, weight: .bold),
            color: .white,
            alignment: .center
        )
        self.numberLabel = numLabel

        let badgeSize: CGFloat = 26
        let hPad: CGFloat = 12
        let gap: CGFloat = 8
        let totalW = ceil(hPad + badgeSize + gap + hintLabel.idealWidth + hPad)
        let totalH: CGFloat = CaptureHudMetrics.barHeight

        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let originX = round(visible.midX - totalW / 2)
        let originY = round(visible.maxY - totalH - 22)

        let panel = NSPanel(
            contentRect: NSRect(x: originX, y: originY, width: totalW, height: totalH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        self.panel = panel

        let host = ClickableCountdownHostView(frame: NSRect(x: 0, y: 0, width: totalW, height: totalH))
        host.wantsLayer = true
        host.layer?.backgroundColor = DesignTokens.Theme.Capture.surface.dark.cgColor
        host.layer?.cornerRadius = totalH / 2
        host.layer?.cornerCurve = .continuous
        host.layer?.borderWidth = 1
        host.layer?.borderColor = DesignTokens.Theme.Capture.border.dark.cgColor

        let badge = NSView(frame: NSRect(x: hPad, y: (totalH - badgeSize) / 2, width: badgeSize, height: badgeSize))
        badge.wantsLayer = true
        badge.layer?.cornerRadius = badgeSize / 2
        let grad = CAGradientLayer()
        grad.frame = badge.bounds
        grad.colors = DesignTokens.Aurora.gradientCGColors(isDark: true)
        grad.startPoint = CGPoint(x: 0, y: 0.5)
        grad.endPoint = CGPoint(x: 1, y: 0.5)
        grad.cornerRadius = badgeSize / 2
        badge.layer?.addSublayer(grad)
        numLabel.frame = badge.bounds
        badge.addSubview(numLabel)
        host.addSubview(badge)

        hintLabel.frame = NSRect(
            x: hPad + badgeSize + gap,
            y: (totalH - 20) / 2,
            width: hintLabel.idealWidth,
            height: 20
        )
        host.addSubview(hintLabel)

        host.onClick = { [weak self] in
            self?.cancel()
        }
        panel.contentView = host
    }

    deinit {
        cleanupAll()
    }

    func start() {
        panel.orderFrontRegardless()
        installKeyMonitor()
        pulseBadge()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        self.timer = timer
        timer.resume()
    }

    func cancel() {
        fireWorkItem?.cancel()
        fireWorkItem = nil
        guard !isFinished else { return }
        isFinished = true
        cleanupTimerAndMonitor()
        panel.orderOut(nil)
        panel.close()
        onCancel()
    }

    private func tick() {
        guard !isFinished else { return }
        remainingSeconds -= 1
        if remainingSeconds <= 0 {
            isFinished = true
            cleanupTimerAndMonitor()
            panel.orderOut(nil)
            panel.close()
            // Allow one compositor frame (~75ms) so the hidden countdown pill never appears in capture
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.fireWorkItem = nil
                self.onFire()
            }
            fireWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.075, execute: work)
            return
        }
        numberLabel.stringValue = "\(remainingSeconds)"
        pulseBadge()
    }

    private func pulseBadge() {
        guard PinMotion.allowsTransform, let layer = numberLabel.superview?.layer else { return }
        PinMotion.pop(layer: layer, peakScale: 1.18)
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Int(event.keyCode) == kVK_Escape {
                self?.cancel()
                return nil
            }
            return event
        }
    }

    private func cleanupTimerAndMonitor() {
        timer?.cancel()
        timer = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func cleanupAll() {
        fireWorkItem?.cancel()
        fireWorkItem = nil
        cleanupTimerAndMonitor()
    }
}

private final class ClickableCountdownHostView: NSView {
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}
