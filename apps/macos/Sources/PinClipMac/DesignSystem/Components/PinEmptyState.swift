import AppKit
import QuartzCore

/// Pure AppKit `PinEmptyStateView` (large SF Symbol + subtle aurora radial glow + title + subtitle/keycap hint).
/// Plays a `gentle` fade + 6pt rise when revealed.
final class PinEmptyStateView: NSView {
    private let stackContainer = NSView()
    private let glowLayer = CAGradientLayer()
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton()
    private var wasHidden = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        stackContainer.wantsLayer = true
        stackContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackContainer)

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 18
        iconBadge.layer?.cornerCurve = .continuous
        iconBadge.layer?.borderWidth = 0.75
        iconBadge.translatesAutoresizingMaskIntoConstraints = false

        glowLayer.type = .radial
        glowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        glowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        glowLayer.locations = [0.0, 1.0]
        stackContainer.layer?.addSublayer(glowLayer)

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .medium)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(iconView)

        titleLabel.font = DesignTokens.TypeScale.title.font
        titleLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = DesignTokens.TypeScale.caption.font
        subtitleLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        subtitleLabel.alignment = .center
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        stackContainer.addSubview(iconBadge)
        stackContainer.addSubview(titleLabel)
        actionButton.bezelStyle = .rounded
        actionButton.isHidden = true
        let details = NSStackView(views: [subtitleLabel, actionButton])
        details.orientation = .vertical
        details.alignment = .centerX
        details.spacing = DesignTokens.Space.s2
        details.detachesHiddenViews = true
        details.translatesAutoresizingMaskIntoConstraints = false
        stackContainer.addSubview(details)

        NSLayoutConstraint.activate([
            stackContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            stackContainer.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -6),
            stackContainer.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),

            iconBadge.topAnchor.constraint(equalTo: stackContainer.topAnchor),
            iconBadge.centerXAnchor.constraint(equalTo: stackContainer.centerXAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 56),
            iconBadge.heightAnchor.constraint(equalToConstant: 56),

            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: iconBadge.bottomAnchor, constant: DesignTokens.Space.s3),
            titleLabel.leadingAnchor.constraint(equalTo: stackContainer.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: stackContainer.trailingAnchor),

            details.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            details.leadingAnchor.constraint(equalTo: stackContainer.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: stackContainer.trailingAnchor),
            details.bottomAnchor.constraint(equalTo: stackContainer.bottomAnchor)
        ])

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let badgeCenter = CGPoint(x: iconBadge.frame.midX, y: iconBadge.frame.midY)
        glowLayer.frame = CGRect(x: badgeCenter.x - 54, y: badgeCenter.y - 54, width: 108, height: 108)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func configure(symbol: String, title: String, subtitle: String) {
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
    }

    func setAction(title: String?, target: AnyObject? = nil, action: Selector? = nil) {
        actionButton.title = title ?? ""
        actionButton.target = target
        actionButton.action = action
        actionButton.isHidden = title == nil
    }

    func setVisible(_ visible: Bool) {
        let becomingVisible = visible && wasHidden
        wasHidden = !visible
        isHidden = !visible

        guard becomingVisible, let layer = stackContainer.layer else { return }
        if PinMotion.allowsTransform {
            var from = CATransform3DIdentity
            from = CATransform3DTranslate(from, 0, -6, 0)
            layer.transform = CATransform3DIdentity
            let move = PinMotion.springAnimation(
                DesignTokens.Motion.Spring.gentle,
                keyPath: "transform",
                from: NSValue(caTransform3D: from),
                to: NSValue(caTransform3D: CATransform3DIdentity)
            )
            layer.add(move, forKey: "empty.rise")
        }
        if PinMotion.allowsFade {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = DesignTokens.Motion.Duration.normal
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.opacity = 1.0
            layer.add(fade, forKey: "empty.fade")
        }
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        iconBadge.layer?.backgroundColor = DesignTokens.Theme.Card.rest.cgColor(isDark: isDark)
        iconBadge.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        iconView.contentTintColor = DesignTokens.Aurora.mid.resolved(isDark: isDark)
        let glowColor = DesignTokens.Aurora.glow.resolved(isDark: isDark)
        glowLayer.colors = [
            glowColor.withAlphaComponent(isDark ? 0.28 : 0.18).cgColor,
            glowColor.withAlphaComponent(0.0).cgColor
        ]
    }
}
