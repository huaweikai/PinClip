import AppKit
import QuartzCore
import SwiftUI

/// `PinSkeletonView` — 3-bar shimmering placeholder for translation loading states.
/// Uses a single GPU `CAGradientLayer` shimmer sweep when `PinMotion.allowsLoops` is true,
/// falls back to a calm static bar under ReduceMotion / Simplified / Off, and stops on removal.
struct PinSkeletonView: View {
    var lineCount: Int = 3
    private let widthFractions: [CGFloat] = [0.94, 0.82, 0.58, 0.74]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0..<lineCount, id: \.self) { idx in
                let fraction = widthFractions[idx % widthFractions.count]
                GeometryReader { geo in
                    PinSkeletonBar(delay: Double(idx) * 0.12)
                        .frame(width: max(40, geo.size.width * fraction), height: 12)
                }
                .frame(height: 12)
            }
        }
    }
}

private struct PinSkeletonBar: NSViewRepresentable {
    let delay: TimeInterval

    func makeNSView(context: Context) -> PinSkeletonBarNSView {
        PinSkeletonBarNSView(delay: delay)
    }

    func updateNSView(_ nsView: PinSkeletonBarNSView, context: Context) {
        nsView.refreshAnimation()
    }
}

private final class PinSkeletonBarNSView: NSView {
    private let delay: TimeInterval
    private let shimmerLayer = CAGradientLayer()

    init(delay: TimeInterval) {
        self.delay = delay
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.locations = [0.0, 0.5, 1.0]
        layer?.addSublayer(shimmerLayer)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            shimmerLayer.removeAllAnimations()
        } else {
            refreshAnimation()
        }
    }

    override func layout() {
        super.layout()
        refreshAnimation()
    }

    private func applyColors() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        layer?.backgroundColor = DesignTokens.Theme.Control.track.cgColor(isDark: isDark)
        let highlight = isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : DesignTokens.Aurora.mid.resolved(isDark: false).withAlphaComponent(0.16)
        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            highlight.cgColor,
            NSColor.clear.cgColor
        ]
    }

    func refreshAnimation() {
        applyColors()
        guard window != nil, bounds.width > 8, bounds.height > 2 else { return }
        shimmerLayer.removeAnimation(forKey: "skeleton.x")

        guard PinMotion.allowsLoops else {
            shimmerLayer.isHidden = true
            return
        }

        shimmerLayer.isHidden = false
        let bandW = max(60, bounds.width * 0.55)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = CGRect(x: -bandW, y: 0, width: bandW, height: bounds.height)
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = -bandW * 0.5
        anim.toValue = bounds.width + bandW * 0.5
        anim.duration = DesignTokens.Motion.Duration.skeleton
        anim.beginTime = CACurrentMediaTime() + delay
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        shimmerLayer.add(anim, forKey: "skeleton.x")
    }
}
