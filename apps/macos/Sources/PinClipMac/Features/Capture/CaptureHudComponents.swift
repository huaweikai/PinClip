import AppKit

/// Shared geometry, styling, and vertically-centered AppKit controls for floating capture HUDs
/// (Region Screen Recorder & Scrolling Screenshot). All colors, radii, spacing, and typography
/// come directly from `DesignTokens` so both floating toolbars share identical alignment and padding.
enum CaptureHudMetrics {
    static let barHeight: CGFloat = 40
    static let controlHeight: CGFloat = 28
    static let controlY: CGFloat = (barHeight - controlHeight) / 2 // 6pt top & bottom
    static let outerPadding: CGFloat = DesignTokens.Space.s2       // 8pt left & right
    static let opticalLeadingPadding: CGFloat = 10                 // optical balance for leading icon/dot
    static let itemGap: CGFloat = 6
    static let tightGap: CGFloat = 2
    static let dividerGap: CGFloat = DesignTokens.Space.s2         // 8pt each side of 1pt divider
    static let dividerHeight: CGFloat = 16
    static let dividerY: CGFloat = (barHeight - dividerHeight) / 2 // 12pt
    static let frameOutset: CGFloat = 3
    static let panelGapFromFrame: CGFloat = 10
    static let screenEdgeInset: CGFloat = DesignTokens.Space.s2    // 8pt

    static func makeSurfaceHost(width: CGFloat, height: CGFloat = barHeight) -> NSView {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        host.wantsLayer = true
        host.layer?.backgroundColor = DesignTokens.Theme.Capture.surface.dark.cgColor
        host.layer?.cornerRadius = DesignTokens.Radius.capturePanel
        host.layer?.cornerCurve = .continuous
        host.layer?.borderWidth = 1
        host.layer?.borderColor = DesignTokens.Theme.Capture.border.dark.cgColor
        return host
    }

    static func makeDivider() -> NSView {
        let divider = NSView(frame: NSRect(x: 0, y: dividerY, width: 1, height: dividerHeight))
        divider.wantsLayer = true
        divider.layer?.backgroundColor = DesignTokens.Theme.Capture.divider.dark.cgColor
        return divider
    }

    /// Computes a clamped screen frame for the floating control bar placed 10pt outside the capture frame border.
    static func controlBarFrame(width: CGFloat, appKitRect: NSRect, screenFrame: NSRect) -> NSRect {
        let height = barHeight
        let clampedW = min(width, max(200, screenFrame.width - screenEdgeInset * 2))
        var x = round(appKitRect.midX - clampedW / 2)
        let minX = screenFrame.minX + screenEdgeInset
        let maxX = max(minX, screenFrame.maxX - clampedW - screenEdgeInset)
        x = min(max(minX, x), maxX)

        let gapFromRect = frameOutset + panelGapFromFrame // 13pt from capture rect = 10pt from border outer edge
        let y: CGFloat
        if appKitRect.minY - gapFromRect - height >= screenFrame.minY + screenEdgeInset {
            y = round(appKitRect.minY - gapFromRect - height)
        } else if appKitRect.maxY + gapFromRect + height <= screenFrame.maxY - screenEdgeInset {
            y = round(appKitRect.maxY + gapFromRect)
        } else {
            y = round(screenFrame.maxY - height - DesignTokens.Space.s4)
        }
        return NSRect(x: x, y: y, width: clampedW, height: height)
    }
}

/// Custom `NSTextFieldCell` that centers single-line text vertically inside its bounds,
/// eliminating AppKit's default top-aligned label drift against centered pill buttons
/// while preserving AppKit's native truncation (`byTruncatingTail`) and alignment.
private final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let base = super.drawingRect(forBounds: rect)
        let textHeight = ceil(attributedStringValue.size().height)
        guard base.height > textHeight else { return base }
        let dy = floor((base.height - textHeight) / 2.0)
        return NSRect(x: base.origin.x, y: base.origin.y + dy, width: base.width, height: textHeight)
    }
}

/// Single-line HUD label whose text is mathematically centered vertically inside its frame
/// and exposes exact intrinsic width for dynamic layout without dead space.
final class CaptureHudLabel: NSTextField {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureCell()
    }

    convenience init(
        text: String = "",
        font: NSFont = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium),
        color: NSColor = DesignTokens.Theme.Capture.label.dark,
        alignment: NSTextAlignment = .left
    ) {
        self.init(frame: .zero)
        self.font = font
        self.textColor = color
        self.alignment = alignment
        self.stringValue = text
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func configureCell() {
        let centered = VerticallyCenteredTextFieldCell(textCell: "")
        centered.isEditable = false
        centered.isSelectable = false
        centered.isBordered = false
        centered.drawsBackground = false
        centered.lineBreakMode = .byTruncatingTail
        centered.usesSingleLineMode = true
        self.cell = centered
        self.isEditable = false
        self.isSelectable = false
        self.isBezeled = false
        self.drawsBackground = false
        self.lineBreakMode = .byTruncatingTail
        self.usesSingleLineMode = true
    }

    var idealWidth: CGFloat {
        let resolvedFont = font ?? .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium)
        let measured = (stringValue as NSString).size(withAttributes: [.font: resolvedFont]).width
        return ceil(measured) + 2
    }
}

/// Compact pill badge with symmetric horizontal padding and vertically-centered monospace text.
final class CaptureHudBadge: NSView {
    private static let horizontalPadding: CGFloat = 8
    static let badgeHeight: CGFloat = 22

    private let label = CaptureHudLabel(
        font: .monospacedSystemFont(ofSize: 10.5, weight: .semibold),
        color: DesignTokens.Theme.Capture.label.dark,
        alignment: .center
    )

    var text: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            needsLayout = true
        }
    }

    var idealWidth: CGFloat {
        ceil(label.idealWidth + Self.horizontalPadding * 2)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = DesignTokens.Theme.Capture.control.dark.cgColor
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        label.frame = bounds.insetBy(dx: Self.horizontalPadding, dy: 0)
    }
}

/// Interactive pill / icon button for dark capture HUD bars.
/// Renders icon + gap + text symmetrically centered inside `bounds`, provides hover/press feedback,
/// accepts first-mouse clicks in non-activating panels, and computes exact `idealWidth`.
final class CaptureHudButton: NSButton {
    enum Style {
        case subtle
        case ghost
        case active
        case activeSoft
        case danger
        case success
        case dangerGhost
        case dangerSubtle
    }

    private static let pillHorizontalPadding: CGFloat = 10
    private static let iconTitleGap: CGFloat = 5
    private static let iconOnlySize: CGFloat = CaptureHudMetrics.controlHeight

    var style: Style = .subtle {
        didSet {
            rebuildIcon()
            needsDisplay = true
        }
    }
    var pillTitle: String = "" {
        didSet { needsDisplay = true }
    }
    var symbolName: String? {
        didSet {
            rebuildIcon()
            needsDisplay = true
        }
    }
    var symbolPointSize: CGFloat = 11.5 {
        didSet {
            rebuildIcon()
            needsDisplay = true
        }
    }
    var pillFont: NSFont = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold) {
        didSet { needsDisplay = true }
    }
    var iconOnly: Bool = false {
        didSet { needsDisplay = true }
    }
    var customIconTint: NSColor? {
        didSet { needsDisplay = true }
    }
    var customTextColor: NSColor? {
        didSet { needsDisplay = true }
    }
    var cornerRadius: CGFloat = DesignTokens.Radius.captureButton {
        didSet { needsDisplay = true }
    }
    var minWidth: CGFloat = 0

    private var cachedIcon: NSImage?
    private var cachedIconTint: NSColor?
    private var isHovered = false
    private var trackingRef: NSTrackingArea?

    override var isFlipped: Bool { true }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled { isHovered = false }
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        image = nil
        wantsLayer = true
    }

    convenience init(
        title: String = "",
        symbol: String? = nil,
        style: Style = .subtle,
        iconOnly: Bool = false,
        font: NSFont = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold),
        tooltip: String? = nil,
        target: AnyObject? = nil,
        action: Selector? = nil
    ) {
        self.init(frame: NSRect(x: 0, y: 0, width: Self.iconOnlySize, height: CaptureHudMetrics.controlHeight))
        self.pillTitle = title
        self.symbolName = symbol
        self.style = style
        self.iconOnly = iconOnly
        self.pillFont = font
        self.toolTip = tooltip
        self.target = target
        self.action = action
        rebuildIcon()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    var idealWidth: CGFloat {
        if iconOnly || (pillTitle.isEmpty && symbolName != nil) {
            return max(minWidth, Self.iconOnlySize)
        }
        let textW = (pillTitle as NSString).size(withAttributes: [.font: pillFont]).width
        let iconW: CGFloat
        if let icon = resolvedIcon(tint: foregroundColor) {
            iconW = icon.size.width + Self.iconTitleGap
        } else {
            iconW = 0
        }
        let natural = ceil(Self.pillHorizontalPadding + iconW + textW + Self.pillHorizontalPadding)
        return max(minWidth, natural)
    }

    private func rebuildIcon() {
        cachedIcon = nil
        cachedIconTint = nil
    }

    private var foregroundColor: NSColor {
        if let customTextColor { return customTextColor }
        switch style {
        case .active, .danger, .success:
            return DesignTokens.Theme.Text.onAccent.dark
        case .dangerGhost, .dangerSubtle:
            return DesignTokens.Theme.Capture.alert.dark
        case .subtle, .ghost, .activeSoft:
            return DesignTokens.Theme.Capture.label.dark
        }
    }

    private var iconTintColor: NSColor {
        customIconTint ?? foregroundColor
    }

    private func resolvedIcon(tint: NSColor) -> NSImage? {
        guard let symbolName, !symbolName.isEmpty else { return nil }
        if let cachedIcon, cachedIconTint == tint {
            return cachedIcon
        }
        let weight: NSFont.Weight = (style == .danger || style == .success || style == .active) ? .semibold : .medium
        let cfg = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip ?? pillTitle)?
            .withSymbolConfiguration(cfg)
        cachedIcon = img
        cachedIconTint = tint
        return img
    }

    private var baseFillColor: NSColor? {
        switch style {
        case .subtle, .dangerSubtle:
            return DesignTokens.Theme.Capture.control.dark
        case .ghost, .dangerGhost:
            return nil
        case .active:
            return DesignTokens.Theme.Capture.active.dark
        case .activeSoft:
            return DesignTokens.Theme.Capture.active.dark.withAlphaComponent(0.36)
        case .danger:
            return DesignTokens.Theme.Status.danger.light
        case .success:
            return DesignTokens.Theme.Capture.success.dark
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let effectiveAlpha: CGFloat = isEnabled ? 1.0 : 0.40
        let bgPath = NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius)

        if let base = baseFillColor {
            base.withAlphaComponent(base.alphaComponent * effectiveAlpha).setFill()
            bgPath.fill()
            if isEnabled && isHighlighted {
                NSColor.black.withAlphaComponent(0.18).setFill()
                bgPath.fill()
            } else if isEnabled && isHovered {
                NSColor.white.withAlphaComponent(0.10).setFill()
                bgPath.fill()
            }
        } else if isEnabled && (isHighlighted || isHovered) {
            let hoverColor = isHighlighted
                ? DesignTokens.Theme.Capture.hover.dark
                : DesignTokens.Theme.Capture.control.dark
            hoverColor.setFill()
            bgPath.fill()
        }

        let fg = foregroundColor.withAlphaComponent(foregroundColor.alphaComponent * effectiveAlpha)
        let iconTint = iconTintColor.withAlphaComponent(iconTintColor.alphaComponent * effectiveAlpha)
        let icon = resolvedIcon(tint: iconTint)

        if iconOnly || pillTitle.isEmpty {
            if let icon {
                let sz = icon.size
                let rect = NSRect(
                    x: round((bounds.width - sz.width) / 2.0),
                    y: round((bounds.height - sz.height) / 2.0),
                    width: sz.width,
                    height: sz.height
                )
                icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            }
            return
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: fg
        ]
        let textSize = (pillTitle as NSString).size(withAttributes: attrs)
        let iconSize = icon?.size ?? .zero
        let totalContentW = (icon != nil ? iconSize.width + Self.iconTitleGap : 0) + textSize.width
        var cursorX = round((bounds.width - totalContentW) / 2.0)

        if let icon {
            let iconY = round((bounds.height - iconSize.height) / 2.0)
            let iconRect = NSRect(x: cursorX, y: iconY, width: iconSize.width, height: iconSize.height)
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            cursorX += iconSize.width + Self.iconTitleGap
        }

        let textY = floor((bounds.height - textSize.height) / 2.0)
        (pillTitle as NSString).draw(at: NSPoint(x: cursorX, y: textY), withAttributes: attrs)
    }
}

/// Concentric 2-option segmented track (e.g. MP4 | GIF) matching `CaptureHudMetrics.controlHeight`.
final class CaptureHudSegmentedTrack: NSView {
    private static let innerInset: CGFloat = 2
    private static let segmentRadius: CGFloat = DesignTokens.Radius.captureButton - innerInset // 4pt concentric

    private let buttons: [CaptureHudButton]
    var selectedIndex: Int = 0 {
        didSet { refreshStyles() }
    }
    var isEnabled: Bool = true {
        didSet { buttons.forEach { $0.isEnabled = isEnabled } }
    }

    var onSelect: ((Int) -> Void)?

    var idealWidth: CGFloat {
        let segW = maxSegmentWidth
        return Self.innerInset * 2 + segW * CGFloat(buttons.count)
    }

    private var maxSegmentWidth: CGFloat {
        let maxW = buttons.map { max(38, $0.idealWidth - 4) }.max() ?? 40
        return ceil(maxW)
    }

    init(titles: [String]) {
        self.buttons = titles.enumerated().map { idx, title in
            let btn = CaptureHudButton(
                title: title,
                style: .ghost,
                font: .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)
            )
            btn.cornerRadius = Self.segmentRadius
            btn.tag = idx
            return btn
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 84, height: CaptureHudMetrics.controlHeight))
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.captureButton
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = DesignTokens.Theme.Capture.control.dark.cgColor

        for btn in buttons {
            btn.target = self
            btn.action = #selector(tapSegment(_:))
            addSubview(btn)
        }
        refreshStyles()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        let count = max(1, buttons.count)
        let innerH = bounds.height - Self.innerInset * 2
        let segW = (bounds.width - Self.innerInset * 2) / CGFloat(count)
        for (idx, btn) in buttons.enumerated() {
            btn.frame = NSRect(
                x: Self.innerInset + CGFloat(idx) * segW,
                y: Self.innerInset,
                width: segW,
                height: innerH
            )
        }
    }

    private func refreshStyles() {
        for (idx, btn) in buttons.enumerated() {
            btn.style = (idx == selectedIndex) ? .active : .ghost
            btn.customTextColor = (idx == selectedIndex)
                ? DesignTokens.Theme.Text.onAccent.dark
                : DesignTokens.Theme.Capture.secondary.dark
        }
    }

    @objc private func tapSegment(_ sender: NSButton) {
        guard isEnabled else { return }
        onSelect?(sender.tag)
    }
}
