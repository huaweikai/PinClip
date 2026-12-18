import AppKit
import QuartzCore
import SwiftUI

/// SwiftUI floating capsule toast (`PinHUD`) matching Vivid Glass L3 spec.
/// Bounces up 8pt on entrance and fades out cleanly on dismissal.
struct PinHUDView: View {
    let text: String
    var icon: String? = nil
    var isError: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(isError ? DesignTokens.Theme.Status.danger.color : DesignTokens.Theme.Status.success.color)
            }
            Text(text)
                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                .lineLimit(1)
        }
        .padding(.horizontal, DesignTokens.Space.s3)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(
                    isError ? DesignTokens.Theme.Status.danger.color.opacity(0.45) : DesignTokens.Theme.Border.strong.color,
                    lineWidth: 0.75
                )
        )
        .shadow(
            color: Color.black.opacity(DesignTokens.Shadow.float.opacity),
            radius: DesignTokens.Shadow.float.blur / 2,
            y: DesignTokens.Shadow.float.y
        )
        .allowsHitTesting(false)
    }
}

/// Pure AppKit floating capsule HUD for `ClipboardPanelNSView` (zero SwiftUI residency).
final class PinHUDAppKitView: NSView {
    private let bgView = NSVisualEffectView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var dismissWorkItem: DispatchWorkItem?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        alphaValue = 0

        bgView.material = .hudWindow
        bgView.blendingMode = .withinWindow
        bgView.state = .active
        bgView.wantsLayer = true
        bgView.layer?.cornerRadius = 13
        bgView.layer?.cornerCurve = .continuous
        bgView.layer?.borderWidth = 0.75
        bgView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bgView)

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        bgView.addSubview(iconView)

        label.font = DesignTokens.TypeScale.caption.font
        label.textColor = DesignTokens.Theme.Text.primary.dynamic
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        bgView.addSubview(label)

        NSLayoutConstraint.activate([
            bgView.topAnchor.constraint(equalTo: topAnchor),
            bgView.bottomAnchor.constraint(equalTo: bottomAnchor),
            bgView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bgView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bgView.heightAnchor.constraint(equalToConstant: 26),

            iconView.leadingAnchor.constraint(equalTo: bgView.leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: bgView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: bgView.trailingAnchor, constant: -11),
            label.centerYAnchor.constraint(equalTo: bgView.centerYAnchor)
        ])

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        dismissWorkItem?.cancel()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        bgView.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = Float(DesignTokens.Shadow.float.opacity)
        layer?.shadowRadius = DesignTokens.Shadow.float.blur / 2
        layer?.shadowOffset = CGSize(width: 0, height: -DesignTokens.Shadow.float.y)
    }

    func show(text: String, symbol: String = "checkmark.circle.fill", tint: NSColor = DesignTokens.Theme.Status.success.dynamic, duration: TimeInterval = 1.4) {
        dismissWorkItem?.cancel()
        label.stringValue = text
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iconView.contentTintColor = tint
        isHidden = false
        refreshAppearance()

        if PinMotion.allowsTransform, let layer {
            layer.removeAllAnimations()
            var from = CATransform3DIdentity
            from = CATransform3DTranslate(from, 0, -8, 0)
            from = CATransform3DScale(from, 0.94, 0.94, 1)
            layer.transform = CATransform3DIdentity
            let spring = PinMotion.springAnimation(
                DesignTokens.Motion.Spring.bouncy,
                keyPath: "transform",
                from: NSValue(caTransform3D: from),
                to: NSValue(caTransform3D: CATransform3DIdentity)
            )
            layer.add(spring, forKey: "hud.in")
        }

        if PinMotion.allowsFade {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = DesignTokens.Motion.Duration.fast
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }

        let work = DispatchWorkItem { [weak self] in
            self?.dismiss()
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func dismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        guard !isHidden else { return }

        if PinMotion.allowsFade {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = DesignTokens.Motion.Duration.fast
                ctx.timingFunction = PinMotion.exitTimingFunction
                animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.alphaValue < 0.05 else { return }
                self.isHidden = true
            })
        } else {
            alphaValue = 0
            isHidden = true
        }
    }
}
