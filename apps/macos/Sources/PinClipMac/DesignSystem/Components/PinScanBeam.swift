import AppKit
import QuartzCore
import SwiftUI

/// ⭐3 Aurora Scan Beam — sweeps a luminous aurora band top-to-bottom across an image during OCR / image translation.
///
/// Backed by a single `CAGradientLayer` inside a pass-through `NSView` so it runs on the GPU,
/// honors `PinMotion.allowsLoops`, and immediately stops animations when hidden or removed from its window.
struct PinScanBeamView: NSViewRepresentable {
    let isActive: Bool

    func makeNSView(context: Context) -> PinScanBeamNSView {
        PinScanBeamNSView()
    }

    func updateNSView(_ nsView: PinScanBeamNSView, context: Context) {
        nsView.setActive(isActive)
    }
}

final class PinScanBeamNSView: NSView {
    private let beamLayer = CAGradientLayer()
    private let leadingLineLayer = CAGradientLayer()
    private var isActive = false
    private var isAnimating = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        beamLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        beamLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        beamLayer.locations = [0.0, 0.5, 1.0]
        beamLayer.isHidden = true

        leadingLineLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        leadingLineLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        leadingLineLayer.locations = [0.0, 0.25, 0.5, 0.75, 1.0]
        leadingLineLayer.isHidden = true

        layer?.addSublayer(beamLayer)
        layer?.addSublayer(leadingLineLayer)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopAnimation()
        } else if isActive {
            restartIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        if isActive {
            restartIfNeeded()
        }
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            restartIfNeeded()
        } else {
            stopAnimation()
        }
    }

    private func applyAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        let start = DesignTokens.Aurora.start.resolved(isDark: isDark)
        let mid = DesignTokens.Aurora.mid.resolved(isDark: isDark)
        let end = DesignTokens.Aurora.end.resolved(isDark: isDark)

        beamLayer.colors = [
            start.withAlphaComponent(0.0).cgColor,
            mid.withAlphaComponent(isDark ? 0.34 : 0.28).cgColor,
            end.withAlphaComponent(0.0).cgColor
        ]
        leadingLineLayer.colors = [
            start.withAlphaComponent(0.0).cgColor,
            start.withAlphaComponent(0.9).cgColor,
            mid.withAlphaComponent(1.0).cgColor,
            end.withAlphaComponent(0.9).cgColor,
            end.withAlphaComponent(0.0).cgColor
        ]
    }

    private func restartIfNeeded() {
        guard isActive, window != nil, bounds.width > 2, bounds.height > 2 else { return }
        applyAppearance()
        let beamH = max(44, min(92, bounds.height * 0.26))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        beamLayer.isHidden = false
        leadingLineLayer.isHidden = false
        beamLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: beamH)
        leadingLineLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: 2.5)
        CATransaction.commit()

        guard PinMotion.allowsLoops else {
            beamLayer.removeAllAnimations()
            leadingLineLayer.removeAllAnimations()
            isAnimating = false
            let midPos = CGPoint(x: bounds.midX, y: bounds.midY)
            beamLayer.position = midPos
            leadingLineLayer.position = midPos
            return
        }

        let startY = -beamH * 0.5
        let endY = bounds.height + beamH * 0.5
        let duration = DesignTokens.Motion.Duration.skeleton

        let beamAnim = CABasicAnimation(keyPath: "position.y")
        beamAnim.fromValue = startY
        beamAnim.toValue = endY
        beamAnim.duration = duration
        beamAnim.repeatCount = .infinity
        beamAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let lineAnim = CABasicAnimation(keyPath: "position.y")
        lineAnim.fromValue = startY
        lineAnim.toValue = endY
        lineAnim.duration = duration
        lineAnim.repeatCount = .infinity
        lineAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        beamLayer.position = CGPoint(x: bounds.midX, y: startY)
        leadingLineLayer.position = CGPoint(x: bounds.midX, y: startY)
        beamLayer.removeAnimation(forKey: "scan.y")
        leadingLineLayer.removeAnimation(forKey: "scan.y")
        beamLayer.add(beamAnim, forKey: "scan.y")
        leadingLineLayer.add(lineAnim, forKey: "scan.y")
        isAnimating = true
    }

    private func stopAnimation() {
        beamLayer.removeAllAnimations()
        leadingLineLayer.removeAllAnimations()
        beamLayer.isHidden = true
        leadingLineLayer.isHidden = true
        isAnimating = false
    }
}
