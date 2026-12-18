import AppKit
import QuartzCore
import SwiftUI

/// Motion facade over the generated `DesignTokens.Motion` values.
/// All animations in the app take their parameters from here — never hardcode durations.
enum PinMotion {
    /// User-facing motion level (synced with persisted Rust `AppSettings.motion_level`).
    enum Level: String, CaseIterable {
        case full
        case simplified
        case off
    }

    static var level: Level = .full

    /// macOS system "Reduce Motion" accessibility switch.
    static var systemReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Displacement / scale / spring animations are allowed.
    static var allowsTransform: Bool {
        !systemReduceMotion && level == .full
    }

    /// Fade transitions are allowed (`full` or `simplified`).
    static var allowsFade: Bool {
        level != .off
    }

    /// Looping animations (scan beam, skeleton shimmer, breathing pulse) are allowed.
    static var allowsLoops: Bool {
        !systemReduceMotion && level == .full
    }

    /// All motion disabled (instant).
    static var isOff: Bool { level == .off }

    static func setLevel(_ raw: String) {
        level = Level(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .full
    }

    // MARK: - Haptic Feedback

    /// Triggers subtle macOS trackpad haptic feedback when motion is not turned off.
    static func haptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        guard !isOff else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .default)
    }

    // MARK: - Core Animation

    /// Converts a SwiftUI-style spring (response / dampingFraction) into `CASpringAnimation` physics.
    static func springAnimation(
        _ spec: SpringSpec,
        keyPath: String,
        from: Any?,
        to: Any?
    ) -> CASpringAnimation {
        let omega = 2 * Double.pi / spec.response
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1
        anim.stiffness = CGFloat(omega * omega)
        anim.damping = CGFloat(2 * spec.damping * omega)
        anim.initialVelocity = 0
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        anim.isRemovedOnCompletion = true
        anim.fillMode = .removed
        return anim
    }

    static func timingFunction(_ bezier: (CGFloat, CGFloat, CGFloat, CGFloat)) -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(bezier.0), Float(bezier.1), Float(bezier.2), Float(bezier.3))
    }

    static var exitTimingFunction: CAMediaTimingFunction {
        timingFunction((
            DesignTokens.Motion.easeExit.x1,
            DesignTokens.Motion.easeExit.y1,
            DesignTokens.Motion.easeExit.x2,
            DesignTokens.Motion.easeExit.y2
        ))
    }

    /// Plays a brief 3-cycle horizontal shake on a `CALayer` (empty undo/redo, error feedback).
    static func shake(layer: CALayer?, amplitude: CGFloat = 5) {
        guard allowsTransform, let layer else { return }
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = [0, -amplitude, amplitude, -amplitude * 0.65, amplitude * 0.65, -amplitude * 0.25, 0]
        anim.duration = DesignTokens.Motion.Duration.instant * 3.0
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        anim.isRemovedOnCompletion = true
        layer.add(anim, forKey: "pinclip.shake")
    }

    /// Plays a subtle bouncy scale pop centered on a `CALayer` (color swatch, pin star, check morph).
    static func pop(layer: CALayer?, peakScale: CGFloat = 1.18) {
        guard allowsTransform, let layer else { return }
        let bounds = layer.bounds
        let cx = bounds.midX
        let cy = bounds.midY
        var peak = CATransform3DIdentity
        peak = CATransform3DTranslate(peak, cx, cy, 0)
        peak = CATransform3DScale(peak, peakScale, peakScale, 1)
        peak = CATransform3DTranslate(peak, -cx, -cy, 0)

        let anim = springAnimation(
            DesignTokens.Motion.Spring.bouncy,
            keyPath: "transform",
            from: NSValue(caTransform3D: peak),
            to: NSValue(caTransform3D: CATransform3DIdentity)
        )
        layer.add(anim, forKey: "pinclip.pop")
    }

    /// Plays a single aurora border flash by temporarily animating the layer's own borderColor.
    static func flashBorder(layer: CALayer?, flashColor: CGColor, restingColor: CGColor, restingWidth: CGFloat = 0.75) {
        guard allowsFade, let layer else { return }
        let colorAnim = CAKeyframeAnimation(keyPath: "borderColor")
        colorAnim.values = [restingColor, flashColor, flashColor, restingColor]
        colorAnim.keyTimes = [0, 0.16, 0.45, 1.0]
        colorAnim.duration = DesignTokens.Motion.Duration.slow * 1.4
        colorAnim.isRemovedOnCompletion = true
        layer.add(colorAnim, forKey: "pinclip.borderFlash")

        let widthAnim = CAKeyframeAnimation(keyPath: "borderWidth")
        widthAnim.values = [restingWidth, 1.75, 1.5, restingWidth]
        widthAnim.keyTimes = [0, 0.16, 0.45, 1.0]
        widthAnim.duration = DesignTokens.Motion.Duration.slow * 1.4
        widthAnim.isRemovedOnCompletion = true
        layer.add(widthAnim, forKey: "pinclip.borderWidthFlash")
    }

    /// Stagger delay clamped to `staggerMax` items (default 6; callers like OCR may pass up to 20).
    static func staggerDelay(index: Int, maxAnimated: Int = DesignTokens.Motion.Duration.staggerMax) -> TimeInterval {
        guard allowsTransform, index < maxAnimated else { return 0 }
        return Double(index) * DesignTokens.Motion.Duration.stagger
    }

    // MARK: - SwiftUI

    static func animation(_ spec: SpringSpec) -> Animation {
        .spring(response: spec.response, dampingFraction: spec.damping)
    }

    /// Motion-level-aware SwiftUI animation (`nil` when `.off`, fast ease when `.simplified`, spring when `.full`).
    static func resolved(_ spec: SpringSpec) -> Animation? {
        if isOff { return nil }
        if !allowsTransform {
            return .easeOut(duration: DesignTokens.Motion.Duration.fast)
        }
        return animation(spec)
    }

    static var resolvedFade: Animation? {
        allowsFade ? .easeOut(duration: DesignTokens.Motion.Duration.fast) : nil
    }

    static var instant: Animation {
        .easeOut(duration: DesignTokens.Motion.Duration.instant)
    }

    static var fast: Animation {
        .easeOut(duration: DesignTokens.Motion.Duration.fast)
    }

    static var normal: Animation {
        .easeOut(duration: DesignTokens.Motion.Duration.normal)
    }
}
