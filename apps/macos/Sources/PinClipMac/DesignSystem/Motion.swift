import AppKit
import QuartzCore
import SwiftUI

/// Motion facade over the generated `DesignTokens.Motion` values.
/// All animations in the app take their parameters from here — never hardcode durations.
enum PinMotion {
    /// User-facing motion level (wired to settings in a later stage).
    enum Level: String {
        case full
        case simplified
        case off
    }

    static var level: Level = .full

    /// macOS system "Reduce Motion" accessibility switch.
    static var systemReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Displacement / scale animations are allowed.
    static var allowsTransform: Bool {
        !systemReduceMotion && level == .full
    }

    /// Looping animations (scan beam, skeleton shimmer) are allowed.
    static var allowsLoops: Bool {
        !systemReduceMotion && level == .full
    }

    /// All motion disabled (fade-only / instant).
    static var isOff: Bool { level == .off }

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

    // MARK: - SwiftUI

    static func animation(_ spec: SpringSpec) -> Animation {
        .spring(response: spec.response, dampingFraction: spec.damping)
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
