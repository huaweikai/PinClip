import AppKit
import QuartzCore

/// ⭐2 Aurora Indicator — the single gradient block that slides between options.
///
/// Two styles:
///  - `.pill`: full aurora gradient capsule + soft outer glow (filter chips / segmented controls)
///  - `.row`: `card.selected` fill + 3pt aurora bar + outer glow (list selection)
///
/// Always ONE overlay layer — never per-cell (AGENTS.md: no per-row effects, 120fps discipline).
/// Movement uses `CASpringAnimation` seeded from `presentation()`, so it is interruptible.
final class AuroraIndicatorLayer {
    enum Style {
        case pill
        case row
    }

    private let style: Style
    private let fill: CALayer
    private let bar: CAGradientLayer?
    private let glow = CALayer()

    private(set) var frame: CGRect = .zero
    private var isVisible = false

    init(style: Style) {
        self.style = style
        switch style {
        case .pill:
            let gradient = CAGradientLayer()
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            fill = gradient
            bar = nil
        case .row:
            fill = CALayer()
            let gradient = CAGradientLayer()
            gradient.startPoint = CGPoint(x: 0, y: 1)
            gradient.endPoint = CGPoint(x: 0, y: 0)
            bar = gradient
        }

        fill.cornerCurve = .continuous
        fill.masksToBounds = true
        bar?.cornerCurve = .continuous
        bar?.masksToBounds = true
        glow.masksToBounds = false

        fill.isHidden = true
        bar?.isHidden = true
        glow.isHidden = true
    }

    // MARK: - Installation

    /// Adds the indicator layers to `host`. Call once.
    /// Pass `at: 0` to place the indicator underneath existing sibling layers
    /// (e.g. behind the filter chip buttons so their titles stay readable).
    func install(into host: CALayer, at index: Int? = nil) {
        let layers: [CALayer] = [glow, fill] + (bar.map { [$0] } ?? [])
        if let index {
            for layer in layers.reversed() {
                host.insertSublayer(layer, at: UInt32(index))
            }
        } else {
            for layer in layers {
                host.addSublayer(layer)
            }
        }
    }

    func removeFromSuperlayer() {
        glow.removeFromSuperlayer()
        fill.removeFromSuperlayer()
        bar?.removeFromSuperlayer()
    }

    // MARK: - Appearance

    /// Re-apply token colors for the given appearance (call on `viewDidChangeEffectiveAppearance`).
    func applyColors(isDark: Bool) {
        let radius: CGFloat = style == .pill ? DesignTokens.Radius.control : DesignTokens.Radius.card
        fill.cornerRadius = radius
        glow.shadowColor = DesignTokens.Aurora.glowCGColor(isDark: isDark)
        glow.shadowOpacity = Float(DesignTokens.Aurora.glowOpacity(isDark: isDark))
        glow.shadowRadius = 9
        glow.shadowOffset = .zero

        switch style {
        case .pill:
            (fill as? CAGradientLayer)?.colors = DesignTokens.Aurora.gradientCGColors(isDark: isDark)
            fill.borderWidth = 0
        case .row:
            fill.backgroundColor = DesignTokens.Theme.Card.selected.cgColor(isDark: isDark)
            fill.borderWidth = 1.0
            fill.borderColor = DesignTokens.Aurora.mid
                .resolved(isDark: isDark)
                .withAlphaComponent(isDark ? 0.50 : 0.36)
                .cgColor
            bar?.colors = DesignTokens.Aurora.gradientCGColors(isDark: isDark)
            bar?.cornerRadius = 1.5
            glow.shadowRadius = 7
            glow.shadowOpacity = Float(isDark ? 0.42 : 0.28)
        }
    }

    // MARK: - Geometry

    /// Moves / resizes the indicator. `animated == false` snaps (scroll tracking, first layout).
    func setFrame(_ target: CGRect, animated: Bool) {
        guard target.width > 0, target.height > 0 else { return }
        let previous = frame
        frame = target
        setVisible(true)

        let rects = sublayerRects(for: target)
        let spring = DesignTokens.Motion.Spring.snappy

        animateLayer(fill, to: rects.fill, previous: previous, animated: animated, spring: spring)
        animateLayer(glow, to: rects.glow, previous: previous, animated: animated, spring: spring)
        if let bar {
            animateLayer(bar, to: rects.bar, previous: previous, animated: animated, spring: spring)
        }
        // `shadowPath` MUST be in `glow`'s local bounds coordinates (origin .zero),
        // never superlayer `rects.glow` (which would double-offset the shadow).
        let localRect = CGRect(origin: .zero, size: rects.glow.size)
        let localRounded = ShadowSpec.roundedPath(localRect, radius: fill.cornerRadius)
        switch style {
        case .pill:
            glow.shadowPath = localRounded
        case .row:
            // Row overlay sits above table cells: stroke-only shadow path produces a crisp
            // perimeter halo without painting a muddy shadow film over the card text.
            glow.shadowPath = localRounded.copy(
                strokingWithWidth: 2.0,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 4
            )
        }
    }

    func setVisible(_ visible: Bool, animated: Bool = false) {
        guard visible != isVisible else { return }
        isVisible = visible
        let layers = [fill, bar].compactMap { $0 } + [glow]
        for layer in layers {
            if animated && PinMotion.allowsTransform {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = layer.presentation()?.opacity ?? (visible ? 0 : 1)
                anim.toValue = visible ? 1 : 0
                anim.duration = DesignTokens.Motion.Duration.fast
                layer.opacity = visible ? 1 : 0
                layer.add(anim, forKey: "aurora.opacity")
            } else {
                layer.opacity = visible ? 1 : 0
            }
            layer.isHidden = false
        }
    }

    // MARK: - Internals

    private func sublayerRects(for target: CGRect) -> (fill: CGRect, glow: CGRect, bar: CGRect) {
        switch style {
        case .pill:
            return (target, target, .zero)
        case .row:
            // Keep the left aurora accent pill neatly inside the card's straight left edge,
            // clear of the 11pt top/bottom rounded corners.
            let insetY = max(12, target.height * 0.22)
            let barH = max(14, target.height - insetY * 2)
            let barRect = CGRect(
                x: target.minX + 1.5,
                y: target.minY + (target.height - barH) / 2,
                width: 3,
                height: barH
            )
            return (target, target, barRect)
        }
    }

    private func animateLayer(
        _ layer: CALayer,
        to target: CGRect,
        previous: CGRect,
        animated: Bool,
        spring: SpringSpec
    ) {
        let targetPosition = CGPoint(x: target.midX, y: target.midY)
        let targetBounds = CGRect(origin: .zero, size: target.size)

        guard animated, PinMotion.allowsTransform else {
            layer.position = targetPosition
            layer.bounds = targetBounds
            layer.removeAnimation(forKey: "aurora.position")
            layer.removeAnimation(forKey: "aurora.bounds")
            return
        }

        let fromPosition = layer.presentation()?.position ?? CGPoint(x: previous.midX, y: previous.midY)
        let fromBounds = layer.presentation()?.bounds ?? CGRect(origin: .zero, size: previous.size)

        layer.position = targetPosition
        layer.bounds = targetBounds

        layer.add(
            PinMotion.springAnimation(
                spring,
                keyPath: "position",
                from: NSValue(point: fromPosition),
                to: NSValue(point: targetPosition)
            ),
            forKey: "aurora.position"
        )
        layer.add(
            PinMotion.springAnimation(
                spring,
                keyPath: "bounds",
                from: NSValue(rect: fromBounds),
                to: NSValue(rect: targetBounds)
            ),
            forKey: "aurora.bounds"
        )
    }
}
