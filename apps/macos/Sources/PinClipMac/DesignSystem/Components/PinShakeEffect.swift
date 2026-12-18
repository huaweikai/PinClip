import SwiftUI

/// Horizontal shake `GeometryEffect` for SwiftUI (empty undo/redo, error banner, shortcut conflict).
/// Increment `shakes` inside `withAnimation` to play a crisp 3-cycle horizontal shake.
struct PinShakeEffect: GeometryEffect {
    var amplitude: CGFloat = 6
    var shakesPerUnit: CGFloat = 3
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        guard PinMotion.allowsTransform else {
            return ProjectionTransform(.identity)
        }
        let offset = amplitude * sin(animatableData * .pi * 2 * shakesPerUnit)
        return ProjectionTransform(CGAffineTransform(translationX: offset, y: 0))
    }
}

/// Flicker-free staggered fade + slight upward settle for OCR / translated text blocks.
/// Animates only the first `maxAnimated` items; items beyond that appear immediately.
struct PinStaggerRevealModifier: ViewModifier {
    let index: Int
    var maxAnimated: Int = 20
    var yOffset: CGFloat = 4

    @State private var revealed: Bool = false

    func body(content: Content) -> some View {
        let shouldAnimate = PinMotion.allowsFade && index < maxAnimated
        content
            .opacity(shouldAnimate ? (revealed ? 1 : 0) : 1)
            .offset(y: (shouldAnimate && PinMotion.allowsTransform) ? (revealed ? 0 : yOffset) : 0)
            .onAppear {
                guard shouldAnimate, !revealed else { return }
                let delay = PinMotion.allowsTransform
                    ? Double(index) * DesignTokens.Motion.Duration.stagger
                    : 0
                let anim = Animation.easeOut(duration: DesignTokens.Motion.Duration.fast).delay(delay)
                withAnimation(anim) {
                    revealed = true
                }
            }
    }
}

extension View {
    func pinStaggerReveal(index: Int, maxAnimated: Int = 20, yOffset: CGFloat = 4) -> some View {
        modifier(PinStaggerRevealModifier(index: index, maxAnimated: maxAnimated, yOffset: yOffset))
    }
}
