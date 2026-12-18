import SwiftUI

/// ⭐2 SwiftUI `PinSegmentedControl` — capsule track with a single Aurora gradient indicator
/// sliding smoothly between options via `matchedGeometryEffect` + `snappy` spring.
/// Fully macOS 13.0+ compatible.
struct PinSegmentedOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String?
    let icon: String?
    let help: String?

    var id: Value { value }

    init(value: Value, title: String? = nil, icon: String? = nil, help: String? = nil) {
        self.value = value
        self.title = title
        self.icon = icon
        self.help = help
    }
}

struct PinSegmentedControl<Value: Hashable>: View {
    let options: [PinSegmentedOption<Value>]
    @Binding var selection: Value
    var compact: Bool = false
    var onSelect: ((Value) -> Void)? = nil

    @Namespace private var indicatorNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = (selection == option.value)
                Button {
                    if PinMotion.isOff {
                        selection = option.value
                    } else {
                        withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.snappy)) {
                            selection = option.value
                        }
                    }
                    onSelect?(option.value)
                } label: {
                    HStack(spacing: 4) {
                        if let icon = option.icon {
                            Image(systemName: icon)
                                .font(.system(size: compact ? 12 : 12.5, weight: isSelected ? .semibold : .medium))
                        }
                        if let title = option.title {
                            Text(title)
                                .font(.system(size: compact ? 11.5 : 12, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .foregroundColor(
                        isSelected
                            ? DesignTokens.Theme.Text.onAccent.color
                            : DesignTokens.Theme.Text.secondary.color
                    )
                    .padding(.horizontal, option.title != nil ? (compact ? 9 : 11) : (compact ? 7 : 8))
                    .frame(height: compact ? 24 : 26)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
                                .fill(DesignTokens.Aurora.swiftUIGradient)
                                .shadow(
                                    color: DesignTokens.Aurora.glow.color.opacity(0.32),
                                    radius: 6,
                                    x: 0,
                                    y: 1
                                )
                                .matchedGeometryEffect(id: "pin.segmented.indicator", in: indicatorNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(option.help ?? option.title ?? "")
            }
        }
        .padding(3)
        .background(
            DesignTokens.Theme.Control.track.color,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control + 2, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.control + 2, style: .continuous)
                .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
        )
    }
}
