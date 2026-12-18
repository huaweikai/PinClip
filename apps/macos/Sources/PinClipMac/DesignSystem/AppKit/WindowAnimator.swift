import AppKit
import QuartzCore

/// Window-level appear / disappear animator.
///
/// Per docs/design-overhaul.md §6:
///  - animates `contentView.layer` transform + `window.alphaValue` only
///  - NEVER animates `window.setFrame` (expensive, drops frames)
///  - anchor is the cursor / selection point, so the panel grows out of its trigger
///  - reduce-motion falls back to a plain fade
final class WindowAnimator {
    private weak var window: NSWindow?
    private var pendingHide: DispatchWorkItem?

    init(window: NSWindow) {
        self.window = window
    }

    deinit {
        pendingHide?.cancel()
    }

    private var contentLayer: CALayer? {
        let view = window?.contentView
        if view?.wantsLayer != true {
            view?.wantsLayer = true
        }
        return view?.layer
    }

    /// Cancels an in-flight exit animation (0ms reopen path must stay instant).
    func cancelPendingHide() {
        pendingHide?.cancel()
        pendingHide = nil
    }

    /// Show: scale 0.96 → 1 + 6pt rise + fade, anchored at `anchor` (window coordinates).
    func animateIn(anchor: NSPoint?) {
        cancelPendingHide()
        guard let window else { return }

        if PinMotion.isOff {
            window.alphaValue = 1
            window.makeKeyAndOrderFront(nil)
            contentLayer?.removeAnimation(forKey: "window.in")
            contentLayer?.removeAnimation(forKey: "window.out")
            contentLayer?.transform = CATransform3DIdentity
            return
        }

        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)

        guard let layer = contentLayer else {
            window.alphaValue = 1
            return
        }
        layer.removeAnimation(forKey: "window.out")

        let bounds = layer.bounds
        let pivot = anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let spring = DesignTokens.Motion.Spring.bouncy

        if PinMotion.allowsTransform {
            var from = CATransform3DIdentity
            from = CATransform3DTranslate(from, pivot.x, pivot.y, 0)
            from = CATransform3DScale(from, 0.96, 0.96, 1)
            from = CATransform3DTranslate(from, -pivot.x, -pivot.y + 6, 0)

            layer.transform = CATransform3DIdentity
            let anim = PinMotion.springAnimation(
                spring,
                keyPath: "transform",
                from: NSValue(caTransform3D: from),
                to: NSValue(caTransform3D: CATransform3DIdentity)
            )
            layer.add(anim, forKey: "window.in")
        } else {
            layer.removeAnimation(forKey: "window.in")
            layer.transform = CATransform3DIdentity
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = PinMotion.allowsTransform
                ? DesignTokens.Motion.Duration.normal
                : DesignTokens.Motion.Duration.fast
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    /// Hide: reverse of `animateIn`, then `orderOut` in the completion.
    func animateOut(completion: @escaping () -> Void) {
        cancelPendingHide()
        guard let window else {
            completion()
            return
        }

        guard PinMotion.allowsFade, let layer = contentLayer else {
            window.orderOut(nil)
            completion()
            return
        }

        layer.removeAnimation(forKey: "window.in")

        if PinMotion.allowsTransform {
            let bounds = layer.bounds
            let pivot = CGPoint(x: bounds.midX, y: bounds.midY)
            var to = CATransform3DIdentity
            to = CATransform3DTranslate(to, pivot.x, pivot.y, 0)
            to = CATransform3DScale(to, 0.96, 0.96, 1)
            to = CATransform3DTranslate(to, -pivot.x, -pivot.y + 6, 0)

            layer.transform = to
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            anim.toValue = NSValue(caTransform3D: to)
            anim.duration = DesignTokens.Motion.Duration.fast
            anim.timingFunction = PinMotion.exitTimingFunction
            layer.add(anim, forKey: "window.out")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = DesignTokens.Motion.Duration.fast
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: nil)

        let work = DispatchWorkItem { [weak self] in
            guard let self, let window = self.window else { return }
            window.orderOut(nil)
            window.alphaValue = 1
            layer.transform = CATransform3DIdentity
            layer.removeAnimation(forKey: "window.out")
            self.pendingHide = nil
            completion()
        }
        pendingHide = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DesignTokens.Motion.Duration.fast,
            execute: work
        )
    }
}
