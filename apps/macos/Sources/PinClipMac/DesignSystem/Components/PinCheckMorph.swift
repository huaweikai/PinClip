import SwiftUI

/// ⭐5 Check Morph — morphs any copy icon into a green checkmark (scale 0.6→1.1→1 bouncy)
/// and restores automatically after 1.2s.
final class PinCheckMorphState: ObservableObject {
    @Published private(set) var isChecked: Bool = false
    private var restoreWorkItem: DispatchWorkItem?

    deinit {
        restoreWorkItem?.cancel()
    }

    func trigger() {
        restoreWorkItem?.cancel()
        if PinMotion.isOff {
            isChecked = true
        } else {
            withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy)) {
                isChecked = true
            }
        }
        PinMotion.haptic(.generic)

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if PinMotion.isOff {
                self.isChecked = false
            } else {
                withAnimation(PinMotion.resolvedFade) {
                    self.isChecked = false
                }
            }
        }
        restoreWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func reset() {
        restoreWorkItem?.cancel()
        restoreWorkItem = nil
        isChecked = false
    }
}

struct PinCheckMorphIcon: View {
    let icon: String
    let isChecked: Bool
    var size: CGFloat = 12
    var weight: Font.Weight = .medium
    var normalColor: Color = DesignTokens.Theme.Text.primary.color

    var body: some View {
        ZStack {
            Image(systemName: icon)
                .font(.system(size: size, weight: weight))
                .foregroundColor(normalColor)
                .opacity(isChecked ? 0 : 1)
                .scaleEffect(isChecked ? 0.6 : 1.0)

            Image(systemName: "checkmark")
                .font(.system(size: size, weight: .bold))
                .foregroundColor(DesignTokens.Theme.Status.success.color)
                .opacity(isChecked ? 1 : 0)
                .scaleEffect(isChecked ? 1.0 : 0.6)
        }
        .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: isChecked)
    }
}
