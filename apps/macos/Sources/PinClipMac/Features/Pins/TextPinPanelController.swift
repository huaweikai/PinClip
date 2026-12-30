import AppKit
import Carbon
import QuartzCore

/// Pure AppKit floating pinned text note panel (zero SwiftUI residency, zero-leak on close).
/// Supports selectable monospaced/UI text, opacity toggle, click-through mode (`X`),
/// scroll-wheel font zoom, dragging, copy text, and `Esc` / header double-click close.
final class TextPinPanelController: NSObject, NSWindowDelegate {
    private let id: UUID
    private let locale: ThemeLocaleService
    private let panel: FloatingPanel
    private let rootView: TextPinContentView
    private let onClickThroughChanged: (UUID, Bool) -> Void
    private let onClose: (UUID) -> Void

    private var keyMonitor: Any?
    private var didClose = false
    private var isClosing = false
    private var autoDimmedForClickThrough = false
    private var clickThroughPill: PinClickThroughControlPanel?
    private(set) var isClickThrough = false

    init(
        id: UUID,
        text: String,
        isCode: Bool,
        locale: ThemeLocaleService,
        onClickThroughChanged: @escaping (UUID, Bool) -> Void,
        onClose: @escaping (UUID) -> Void
    ) {
        self.id = id
        self.locale = locale
        self.onClickThroughChanged = onClickThroughChanged
        self.onClose = onClose

        // Compute comfortable initial size based on text lines & width
        let lines = text.components(separatedBy: .newlines)
        let maxLineChars = lines.map(\.count).max() ?? 20
        let estW = min(max(CGFloat(maxLineChars) * (isCode ? 7.6 : 8.2) + 44, 280), 560)
        let estH = min(max(CGFloat(lines.count) * 19 + 58, 120), 420)
        let initialSize = NSSize(width: round(estW), height: round(estH))

        let floatingPanel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .resizable, .nonactivatingPanel]
        )
        floatingPanel.minSize = NSSize(width: 220, height: 96)
        floatingPanel.maxSize = NSSize(width: 820, height: 720)
        floatingPanel.hasShadow = true

        let content = TextPinContentView(frame: NSRect(origin: .zero, size: initialSize), text: text, isCode: isCode, locale: locale)
        self.panel = floatingPanel
        self.rootView = content
        super.init()

        panel.delegate = self
        panel.contentView = content
        panel.onEscape = { [weak self] in
            self?.closeAnimated()
        }

        content.onToggleOpacity = { [weak self] semi in
            self?.panel.alphaValue = semi ? 0.68 : 1.0
        }
        content.onToggleClickThrough = { [weak self] in
            guard let self else { return }
            self.setClickThrough(!self.isClickThrough)
        }
        content.onClose = { [weak self] in
            self?.closeAnimated()
        }

        panel.centerOnCursorScreen()
    }

    deinit {
        clickThroughPill?.detach()
        clickThroughPill = nil
        removeKeyMonitor()
    }

    func start(hidden: Bool) {
        if !hidden { panel.makeKeyAndOrderFront(nil) }
        installKeyMonitor()
    }

    func setHidden(_ hidden: Bool) {
        if hidden {
            clickThroughPill?.setHidden(true)
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
            if isClickThrough {
                clickThroughPill?.setHidden(false)
            }
        }
    }

    func setClickThrough(_ enabled: Bool) {
        guard isClickThrough != enabled else { return }
        isClickThrough = enabled
        panel.ignoresMouseEvents = enabled
        if enabled {
            if panel.alphaValue > 0.9 {
                autoDimmedForClickThrough = true
                panel.alphaValue = 0.68
                rootView.setSemiTransparent(true)
            }
            let pill = PinClickThroughControlPanel(
                locale: locale,
                onUnlock: { [weak self] in self?.setClickThrough(false) },
                onClose: { [weak self] in self?.closeAnimated() }
            )
            pill.attach(to: panel, insetTopRight: CGPoint(x: 6, y: 2))
            clickThroughPill = pill
        } else {
            clickThroughPill?.detach()
            clickThroughPill = nil
            if autoDimmedForClickThrough {
                autoDimmedForClickThrough = false
                panel.alphaValue = 1.0
                rootView.setSemiTransparent(false)
            }
        }
        rootView.setClickThroughState(enabled)
        onClickThroughChanged(id, enabled)
        rootView.showHud(
            text: locale.str(enabled ? L10n.Pin.clickThroughOn : L10n.Pin.clickThroughOff),
            symbol: PinClipIcons.clickThrough
        )
    }

    func closeAnimated() {
        guard !isClosing && !didClose else { return }
        isClosing = true
        removeKeyMonitor()
        clickThroughPill?.detach()
        clickThroughPill = nil
        if isClickThrough {
            isClickThrough = false
            panel.ignoresMouseEvents = false
            onClickThroughChanged(id, false)
        }
        guard PinMotion.allowsFade else {
            panel.close()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = DesignTokens.Motion.Duration.fast
            ctx.timingFunction = PinMotion.exitTimingFunction
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.panel.close()
        })
    }

    func closeAndCleanup() {
        panel.close()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch Int(event.keyCode) {
            case kVK_Escape:
                self.closeAnimated()
                return nil
            case kVK_ANSI_X where mods.isEmpty:
                self.setClickThrough(!self.isClickThrough)
                return nil
            case kVK_ANSI_Equal where mods.contains(.command):
                self.rootView.adjustFontSize(delta: 1)
                return nil
            case kVK_ANSI_Minus where mods.contains(.command):
                self.rootView.adjustFontSize(delta: -1)
                return nil
            case kVK_ANSI_0 where mods.contains(.command):
                self.rootView.resetFontSize()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        removeKeyMonitor()
        clickThroughPill?.detach()
        clickThroughPill = nil
        if isClickThrough {
            isClickThrough = false
            onClickThroughChanged(id, false)
        }
        panel.delegate = nil
        panel.contentView = nil
        onClose(id)
    }
}

private final class TextPinContentView: NSView {
    var onToggleOpacity: ((Bool) -> Void)?
    var onToggleClickThrough: (() -> Void)?
    var onClose: (() -> Void)?

    private let rawText: String
    private let isCode: Bool
    private let locale: ThemeLocaleService
    private var fontSize: CGFloat
    private var isSemiTransparent = false
    private var isClickThrough = false

    private let backdrop = NSVisualEffectView()
    private let headerBar = TextPinDragHeaderView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let headerDivider = NSView()
    private let opacityBtn = NSButton()
    private let clickThroughBtn = NSButton()
    private let copyBtn = NSButton()
    private let closeBtn = NSButton()

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let hudToast = PinHUDAppKitView()

    init(frame: NSRect, text: String, isCode: Bool, locale: ThemeLocaleService) {
        self.rawText = text
        self.isCode = isCode
        self.locale = locale
        self.fontSize = isCode ? 12.0 : 13.0
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.pinWindow
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0

        setupViews()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupViews() {
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)

        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.onDoubleClick = { [weak self] in self?.onClose?() }
        backdrop.addSubview(headerBar)

        titleLabel.stringValue = locale.str(L10n.Pin.textTitle)
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(titleLabel)

        configureHeaderIconButton(opacityBtn, symbol: "circle.lefthalf.filled", tip: locale.str(L10n.Pin.toggleOpacity), action: #selector(handleOpacity))
        configureHeaderIconButton(clickThroughBtn, symbol: PinClipIcons.clickThrough, tip: locale.str(L10n.Pin.clickThrough), action: #selector(handleClickThrough))
        configureHeaderIconButton(copyBtn, symbol: PinClipIcons.copy, tip: locale.str(L10n.Common.copy), action: #selector(handleCopy))
        configureHeaderIconButton(closeBtn, symbol: "xmark", tip: locale.str(L10n.Pin.close), action: #selector(handleClose))
        closeBtn.contentTintColor = DesignTokens.Theme.Status.danger.dynamic

        headerBar.addSubview(opacityBtn)
        headerBar.addSubview(clickThroughBtn)
        headerBar.addSubview(copyBtn)
        headerBar.addSubview(closeBtn)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(headerDivider)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textColor = DesignTokens.Theme.Text.primary.dynamic
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = rawText
        applyTextFont()
        scrollView.documentView = textView
        backdrop.addSubview(scrollView)

        hudToast.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(hudToast)

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),

            headerBar.topAnchor.constraint(equalTo: backdrop.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 30),

            titleLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 11),
            titleLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -7),
            closeBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            copyBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -2),
            copyBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            copyBtn.widthAnchor.constraint(equalToConstant: 22),
            copyBtn.heightAnchor.constraint(equalToConstant: 22),

            clickThroughBtn.trailingAnchor.constraint(equalTo: copyBtn.leadingAnchor, constant: -2),
            clickThroughBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            clickThroughBtn.widthAnchor.constraint(equalToConstant: 22),
            clickThroughBtn.heightAnchor.constraint(equalToConstant: 22),

            opacityBtn.trailingAnchor.constraint(equalTo: clickThroughBtn.leadingAnchor, constant: -2),
            opacityBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            opacityBtn.widthAnchor.constraint(equalToConstant: 22),
            opacityBtn.heightAnchor.constraint(equalToConstant: 22),

            headerDivider.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),

            hudToast.centerXAnchor.constraint(equalTo: backdrop.centerXAnchor),
            hudToast.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -10)
        ])
    }

    private func configureHeaderIconButton(_ btn: NSButton, symbol: String, tip: String, action: Selector) {
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        btn.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        btn.toolTip = tip
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        layer?.borderColor = isClickThrough
            ? DesignTokens.Aurora.mid.cgColor(isDark: isDark)
            : DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        headerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        hudToast.refreshAppearance()
    }

    func setSemiTransparent(_ semi: Bool) {
        isSemiTransparent = semi
        opacityBtn.contentTintColor = semi
            ? DesignTokens.Theme.Accent.fg.dynamic
            : DesignTokens.Theme.Text.secondary.dynamic
    }

    func setClickThroughState(_ enabled: Bool) {
        isClickThrough = enabled
        clickThroughBtn.contentTintColor = enabled
            ? DesignTokens.Theme.Accent.fg.dynamic
            : DesignTokens.Theme.Text.secondary.dynamic
        refreshAppearance()
    }

    func showHud(text: String, symbol: String) {
        hudToast.show(text: text, symbol: symbol, tint: DesignTokens.Theme.Accent.fg.dynamic, duration: 1.5)
    }

    func adjustFontSize(delta: CGFloat) {
        fontSize = min(max(fontSize + delta, 10), 24)
        applyTextFont()
    }

    func resetFontSize() {
        fontSize = isCode ? 12.0 : 13.0
        applyTextFont()
    }

    private func applyTextFont() {
        textView.font = isCode
            ? .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            : .systemFont(ofSize: fontSize)
    }

    @objc private func handleOpacity() {
        setSemiTransparent(!isSemiTransparent)
        onToggleOpacity?(isSemiTransparent)
    }

    @objc private func handleClickThrough() {
        onToggleClickThrough?()
    }

    @objc private func handleCopy() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(rawText, forType: .string)
        PinMotion.haptic(.levelChange)
        hudToast.show(
            text: locale.str(L10n.Pin.textCopied),
            symbol: "checkmark.circle.fill",
            tint: DesignTokens.Theme.Status.success.dynamic
        )
    }

    @objc private func handleClose() {
        onClose?()
    }
}

private final class TextPinDragHeaderView: NSView {
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        window?.performDrag(with: event)
    }
}
