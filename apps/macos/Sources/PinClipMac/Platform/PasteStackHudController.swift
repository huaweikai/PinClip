import AppKit

/// Compact non-activating floating HUD for sequential Paste Stack (FIFO / LIFO).
/// Pure AppKit (`NSPanel` with `.nonactivatingPanel` + `canBecomeKey = false`) so clicking
/// Paste Next / Skip / Order / Pause NEVER steals focus from the user's target application.
final class PasteStackHudController {
    struct Callbacks {
        let onPasteNext: () -> Void
        let onSkip: () -> Void
        let onToggleRecording: () -> Void
        let onToggleOrder: () -> Void
        let onClear: () -> Void
        let onClose: () -> Void
    }

    private let panel: NonActivatingStackPanel
    private let contentView: PasteStackHudView
    private var snapshot: PasteStackSnapshot
    private var hasHotkey: Bool

    init(
        snapshot: PasteStackSnapshot,
        locale: ThemeLocaleService,
        hasHotkey: Bool,
        callbacks: Callbacks
    ) {
        self.snapshot = snapshot
        self.hasHotkey = hasHotkey

        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(DesignTokens.PasteStack.width, visible.width), height: DesignTokens.PasteStack.height)
        let origin = NSPoint(
            x: round(visible.midX - size.width * 0.5),
            y: round(visible.minY + DesignTokens.PasteStack.bottomOffset)
        )

        self.panel = NonActivatingStackPanel(contentRect: NSRect(origin: origin, size: size))
        self.contentView = PasteStackHudView(
            frame: NSRect(origin: .zero, size: size),
            locale: locale,
            callbacks: callbacks
        )
        panel.contentView = contentView
        contentView.update(snapshot: snapshot, hasHotkey: hasHotkey)
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func update(snapshot: PasteStackSnapshot, hasHotkey: Bool) {
        self.snapshot = snapshot
        self.hasHotkey = hasHotkey
        contentView.update(snapshot: snapshot, hasHotkey: hasHotkey)
    }

    func refreshAppearanceAndLocale() {
        contentView.applyColors()
        contentView.update(snapshot: snapshot, hasHotkey: hasHotkey)
    }

    func closeAndCleanup() {
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }
}

private final class NonActivatingStackPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class NonActivatingHudButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class PasteStackHudView: NSView {
    private let locale: ThemeLocaleService
    private let callbacks: PasteStackHudController.Callbacks

    private let backdrop = NSVisualEffectView()
    private let borderLayer = CALayer()

    private let recordButton = NonActivatingHudButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countBadge = NSTextField(labelWithString: "")
    private let orderButton = NonActivatingHudButton()
    private let hotkeyPill = NSTextField(labelWithString: "")
    private let skipButton = NonActivatingHudButton()
    private let clearButton = NonActivatingHudButton()
    private let closeButton = NonActivatingHudButton()

    private let previewLabel = NSTextField(labelWithString: "")
    private let pasteNextButton = NonActivatingHudButton()
    private var isRecording: Bool = false
    private var orderTitleText: String = ""

    init(frame: NSRect, locale: ThemeLocaleService, callbacks: PasteStackHudController.Callbacks) {
        self.locale = locale
        self.callbacks = callbacks
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.window
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        setupViews()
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

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        CATransaction.commit()
    }

    private func setupViews() {
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)

        borderLayer.cornerRadius = DesignTokens.Radius.window
        borderLayer.cornerCurve = .continuous
        borderLayer.borderWidth = 1.0
        layer?.addSublayer(borderLayer)

        configureButton(recordButton, action: #selector(handleToggleRecording))
        recordButton.wantsLayer = true
        recordButton.layer?.cornerRadius = DesignTokens.Radius.control

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        countBadge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        countBadge.alignment = .center
        countBadge.wantsLayer = true
        countBadge.layer?.cornerRadius = DesignTokens.Radius.control
        countBadge.translatesAutoresizingMaskIntoConstraints = false

        configureButton(orderButton, action: #selector(handleToggleOrder))
        orderButton.font = .systemFont(ofSize: 10.5, weight: .semibold)
        orderButton.wantsLayer = true
        orderButton.layer?.cornerRadius = DesignTokens.Radius.control

        hotkeyPill.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        hotkeyPill.alignment = .center
        hotkeyPill.wantsLayer = true
        hotkeyPill.layer?.cornerRadius = DesignTokens.Radius.control
        hotkeyPill.translatesAutoresizingMaskIntoConstraints = false

        configureIconButton(skipButton, symbol: PinClipIcons.stackSkip, action: #selector(handleSkip))
        configureIconButton(clearButton, symbol: PinClipIcons.trash, action: #selector(handleClear))
        configureIconButton(closeButton, symbol: PinClipIcons.dismiss, action: #selector(handleClose))

        previewLabel.font = .systemFont(ofSize: 12)
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.translatesAutoresizingMaskIntoConstraints = false

        configureButton(pasteNextButton, action: #selector(handlePasteNext))
        pasteNextButton.font = .systemFont(ofSize: 11.5, weight: .semibold)
        pasteNextButton.wantsLayer = true
        pasteNextButton.layer?.cornerRadius = DesignTokens.Radius.control
        pasteNextButton.setContentHuggingPriority(.required, for: .horizontal)
        pasteNextButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let topRow = NSStackView(views: [
            recordButton, titleLabel, countBadge, orderButton, hotkeyPill, NSView(),
            skipButton, clearButton, closeButton
        ])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = DesignTokens.Space.s1
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let bottomRow = NSStackView(views: [previewLabel, pasteNextButton])
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = DesignTokens.Space.s2
        bottomRow.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topRow)
        addSubview(bottomRow)

        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),

            recordButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            recordButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            countBadge.heightAnchor.constraint(equalToConstant: 18),
            countBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
            orderButton.heightAnchor.constraint(equalToConstant: 20),
            orderButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            hotkeyPill.heightAnchor.constraint(equalToConstant: 18),
            hotkeyPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 38),
            skipButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            skipButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            clearButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            clearButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            closeButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            closeButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            pasteNextButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s6),
            pasteNextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 82),

            topRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DesignTokens.Space.s3),
            topRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DesignTokens.Space.s2),
            topRow.topAnchor.constraint(equalTo: topAnchor, constant: DesignTokens.Space.s2),

            bottomRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DesignTokens.Space.s3),
            bottomRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DesignTokens.Space.s3),
            bottomRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DesignTokens.Space.s2)
        ])
    }

    private func configureButton(_ button: NSButton, action: Selector) {
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureIconButton(_ button: NSButton, symbol: String, action: Selector) {
        configureButton(button, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: DesignTokens.PasteStack.iconSize, weight: .semibold)
        button.wantsLayer = true
        button.layer?.cornerRadius = DesignTokens.Radius.control
    }

    func applyColors() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        borderLayer.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        titleLabel.textColor = DesignTokens.Theme.Text.primary.resolved(isDark: isDark)
        countBadge.textColor = DesignTokens.Theme.Accent.fg.resolved(isDark: isDark)
        countBadge.layer?.backgroundColor = DesignTokens.Theme.Accent.soft.cgColor(isDark: isDark)
        orderButton.contentTintColor = DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)
        orderButton.layer?.backgroundColor = DesignTokens.Theme.Card.rest.cgColor(isDark: isDark)
        if !orderTitleText.isEmpty {
            orderButton.attributedTitle = NSAttributedString(
                string: " \(orderTitleText) ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)
                ]
            )
        }
        recordButton.contentTintColor = isRecording
            ? DesignTokens.Theme.Status.danger.resolved(isDark: isDark)
            : DesignTokens.Theme.Text.tertiary.resolved(isDark: isDark)
        hotkeyPill.textColor = DesignTokens.Theme.Text.tertiary.resolved(isDark: isDark)
        hotkeyPill.layer?.backgroundColor = DesignTokens.Theme.Control.keycap.cgColor(isDark: isDark)
        skipButton.contentTintColor = DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)
        clearButton.contentTintColor = DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)
        closeButton.contentTintColor = DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)
        previewLabel.textColor = DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)

        pasteNextButton.layer?.backgroundColor = pasteNextButton.isEnabled
            ? DesignTokens.Theme.Accent.fill.cgColor(isDark: isDark)
            : DesignTokens.Theme.Card.rest.cgColor(isDark: isDark)
        let titleColor = pasteNextButton.isEnabled
            ? DesignTokens.Theme.Text.onAccent.resolved(isDark: isDark)
            : DesignTokens.Theme.Text.tertiary.resolved(isDark: isDark)
        pasteNextButton.attributedTitle = NSAttributedString(
            string: pasteNextButton.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: titleColor
            ]
        )
    }

    func update(snapshot: PasteStackSnapshot, hasHotkey: Bool) {
        titleLabel.stringValue = locale.str(L10n.Stack.title)
        countBadge.stringValue = " \(snapshot.count) \(locale.str(L10n.Stack.itemsUnit)) "

        let recSymbol = snapshot.recording ? PinClipIcons.stackRecord : PinClipIcons.stackResume
        isRecording = snapshot.recording
        recordButton.image = NSImage(systemSymbolName: recSymbol, accessibilityDescription: nil)
        recordButton.imagePosition = .imageOnly
        recordButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: DesignTokens.PasteStack.iconSize, weight: .semibold)
        recordButton.toolTip = locale.str(snapshot.recording ? L10n.Stack.recordingTooltip : L10n.Stack.pausedTooltip)

        let isFifo = snapshot.order == .fifo
        orderTitleText = locale.str(isFifo ? L10n.Stack.fifo : L10n.Stack.lifo)
        orderButton.toolTip = locale.str(isFifo ? L10n.Stack.fifoTooltip : L10n.Stack.lifoTooltip)

        hotkeyPill.stringValue = " \(locale.str(L10n.Stack.hotkeyMac)) "
        hotkeyPill.isHidden = !hasHotkey

        skipButton.toolTip = locale.str(L10n.Stack.skip)
        clearButton.toolTip = locale.str(L10n.Stack.clear)
        closeButton.toolTip = locale.str(L10n.Stack.close)

        let hasItems = snapshot.count > 0
        skipButton.isEnabled = hasItems
        clearButton.isEnabled = hasItems
        pasteNextButton.isEnabled = hasItems
        pasteNextButton.title = " \(locale.str(L10n.Stack.pasteNext)) "

        if let next = snapshot.next_item {
            let prefix = locale.str(L10n.Stack.nextPrefix)
            if next.kind == "image" {
                previewLabel.stringValue = "\(prefix)\(locale.str(L10n.Stack.imageTag)) \(next.preview)"
            } else {
                previewLabel.stringValue = "\(prefix)\(next.preview)"
            }
        } else {
            previewLabel.stringValue = locale.str(L10n.Stack.emptyHint)
        }

        applyColors()
    }

    @objc private func handleToggleRecording() { callbacks.onToggleRecording() }
    @objc private func handleToggleOrder() { callbacks.onToggleOrder() }
    @objc private func handlePasteNext() { callbacks.onPasteNext() }
    @objc private func handleSkip() { callbacks.onSkip() }
    @objc private func handleClear() { callbacks.onClear() }
    @objc private func handleClose() { callbacks.onClose() }
}
