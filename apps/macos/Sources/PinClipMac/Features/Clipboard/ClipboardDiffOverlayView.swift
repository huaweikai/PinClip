import AppKit

/// Pure-AppKit in-panel Text Diff overlay (opened with ⌘D or Preview Diff button).
/// Supports line + inline character highlights, automatic semantic JSON key-sorted diff,
/// target swapping, and one-click Copy Diff / Pin to Screen. Released completely on `clear()`.
final class ClipboardDiffOverlayView: NSView {
    struct Candidate {
        let id: Int64
        let label: String
        let previewContent: String
        let isTruncated: Bool
    }

    var onClose: (() -> Void)?
    var onCopyPatch: ((String, @escaping (Bool) -> Void) -> Void)?
    var onMakePatch: ((ClipboardDiffInput, @escaping (String?) -> Void) -> Void)?
    var onFeedback: ((ClipboardFeedbackEvent) -> Void)?
    var onPinPatch: ((String) -> Void)?
    var onResolveContent: ((Int64, String, Bool, @escaping (String?) -> Void) -> Void)?
    var onRunDiff: ((ClipboardDiffInput, @escaping (Result<TextDiffResult, Error>) -> Void) -> Void)?

    private let scrimView = NSView()
    private let cardBackdrop = NSVisualEffectView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    private let semanticButton = NSButton()
    private let swapButton = NSButton()
    private let closeButton = NSButton()
    private let headerDivider = NSView()

    private let pickerBar = NSView()
    private let leftCaption = NSTextField(labelWithString: "")
    private let rightCaption = NSTextField(labelWithString: "")
    private let leftPopup = NSPopUpButton()
    private let rightPopup = NSPopUpButton()
    private let pickerDivider = NSView()

    private let textScrollView = NSScrollView()
    private let textView = NSTextView()
    private let footerDivider = NSView()
    private let footerMetaLabel = NSTextField(labelWithString: "")
    private let pinButton = NSButton()
    private let copyButton = NSButton()

    private var candidates: [Candidate] = []
    private var semanticJson = true
    private var diffGeneration: UInt64 = 0
    private var currentInput: ClipboardDiffInput?
    private var lastResult: TextDiffResult?
    private weak var currentLocale: ThemeLocaleService?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupViews() {
        scrimView.wantsLayer = true
        scrimView.translatesAutoresizingMaskIntoConstraints = false
        let click = NSClickGestureRecognizer(target: self, action: #selector(handleScrimClick))
        scrimView.addGestureRecognizer(click)
        addSubview(scrimView)

        cardBackdrop.material = .popover
        cardBackdrop.blendingMode = .withinWindow
        cardBackdrop.state = .active
        cardBackdrop.wantsLayer = true
        cardBackdrop.layer?.cornerRadius = DesignTokens.Radius.card
        cardBackdrop.layer?.cornerCurve = .continuous
        cardBackdrop.layer?.borderWidth = 1
        cardBackdrop.layer?.masksToBounds = true
        cardBackdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardBackdrop)

        // Header
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.body.size, weight: .semibold)
        titleLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        statsLabel.font = .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)
        statsLabel.wantsLayer = true
        statsLabel.layer?.cornerRadius = DesignTokens.Radius.control
        statsLabel.layer?.masksToBounds = true
        statsLabel.translatesAutoresizingMaskIntoConstraints = false

        semanticButton.isBordered = false
        semanticButton.bezelStyle = .regularSquare
        semanticButton.wantsLayer = true
        semanticButton.layer?.cornerRadius = DesignTokens.Radius.control
        semanticButton.layer?.cornerCurve = .continuous
        semanticButton.layer?.borderWidth = 0.75
        semanticButton.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .medium)
        semanticButton.target = self
        semanticButton.action = #selector(handleToggleSemantic)
        semanticButton.isHidden = true
        semanticButton.translatesAutoresizingMaskIntoConstraints = false

        swapButton.isBordered = false
        swapButton.bezelStyle = .regularSquare
        swapButton.image = NSImage(systemSymbolName: PinClipIcons.diffSwap, accessibilityDescription: nil)
        swapButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        swapButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: DesignTokens.TypeScale.caption.size, weight: .medium)
        swapButton.target = self
        swapButton.action = #selector(handleSwap)
        swapButton.translatesAutoresizingMaskIntoConstraints = false

        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.image = NSImage(systemSymbolName: PinClipIcons.dismiss, accessibilityDescription: nil)
        closeButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        closeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: DesignTokens.TypeScale.body.size, weight: .regular)
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(titleLabel)
        header.addSubview(statsLabel)
        header.addSubview(semanticButton)
        header.addSubview(swapButton)
        header.addSubview(closeButton)
        cardBackdrop.addSubview(header)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(headerDivider)

        // Pickers bar
        pickerBar.wantsLayer = true
        pickerBar.translatesAutoresizingMaskIntoConstraints = false

        leftCaption.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)
        leftCaption.textColor = DesignTokens.Theme.Status.danger.dynamic
        leftCaption.translatesAutoresizingMaskIntoConstraints = false

        rightCaption.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .semibold)
        rightCaption.textColor = DesignTokens.Theme.Status.success.dynamic
        rightCaption.translatesAutoresizingMaskIntoConstraints = false

        leftPopup.controlSize = .small
        leftPopup.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size)
        leftPopup.target = self
        leftPopup.action = #selector(handleTargetChanged)
        leftPopup.translatesAutoresizingMaskIntoConstraints = false

        rightPopup.controlSize = .small
        rightPopup.font = .systemFont(ofSize: DesignTokens.TypeScale.caption.size)
        rightPopup.target = self
        rightPopup.action = #selector(handleTargetChanged)
        rightPopup.translatesAutoresizingMaskIntoConstraints = false

        pickerBar.addSubview(leftCaption)
        pickerBar.addSubview(leftPopup)
        pickerBar.addSubview(rightCaption)
        pickerBar.addSubview(rightPopup)
        cardBackdrop.addSubview(pickerBar)

        pickerDivider.wantsLayer = true
        pickerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(pickerDivider)

        // Diff body
        textScrollView.drawsBackground = false
        textScrollView.hasVerticalScroller = true
        textScrollView.hasHorizontalScroller = true
        textScrollView.autohidesScrollers = true
        textScrollView.borderType = .noBorder
        textScrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: DesignTokens.Space.s2, height: DesignTokens.Space.s2)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = []
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textScrollView.documentView = textView
        cardBackdrop.addSubview(textScrollView)

        // Footer
        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(footerDivider)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        footerMetaLabel.font = .monospacedSystemFont(ofSize: DesignTokens.TypeScale.caption.size, weight: .regular)
        footerMetaLabel.textColor = DesignTokens.Theme.Text.tertiary.dynamic
        footerMetaLabel.translatesAutoresizingMaskIntoConstraints = false

        pinButton.bezelStyle = .rounded
        pinButton.controlSize = .small
        pinButton.target = self
        pinButton.action = #selector(handlePinPatch)
        pinButton.translatesAutoresizingMaskIntoConstraints = false

        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.bezelColor = DesignTokens.Theme.Accent.fill.dynamic
        copyButton.target = self
        copyButton.action = #selector(handleCopyPatch)
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(footerMetaLabel)
        footer.addSubview(pinButton)
        footer.addSubview(copyButton)
        cardBackdrop.addSubview(footer)

        NSLayoutConstraint.activate([
            scrimView.topAnchor.constraint(equalTo: topAnchor),
            scrimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrimView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrimView.bottomAnchor.constraint(equalTo: bottomAnchor),

            cardBackdrop.topAnchor.constraint(equalTo: topAnchor, constant: DesignTokens.Space.s4),
            cardBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DesignTokens.Space.s4),
            cardBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DesignTokens.Space.s4),
            cardBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DesignTokens.Space.s4),

            header.topAnchor.constraint(equalTo: cardBackdrop.topAnchor),
            header.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s8),

            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: DesignTokens.Space.s3),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            statsLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: DesignTokens.Space.s2),
            statsLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -DesignTokens.Space.s2),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s4),
            closeButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s4),

            swapButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -DesignTokens.Space.s2),
            swapButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            swapButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s5),
            swapButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s5),

            semanticButton.trailingAnchor.constraint(equalTo: swapButton.leadingAnchor, constant: -DesignTokens.Space.s2),
            semanticButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            semanticButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s5),

            headerDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            pickerBar.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            pickerBar.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            pickerBar.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            pickerBar.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s8 + DesignTokens.Space.s4),

            leftCaption.topAnchor.constraint(equalTo: pickerBar.topAnchor, constant: DesignTokens.Space.s1),
            leftCaption.leadingAnchor.constraint(equalTo: pickerBar.leadingAnchor, constant: DesignTokens.Space.s3),

            leftPopup.topAnchor.constraint(equalTo: leftCaption.bottomAnchor, constant: DesignTokens.Space.s1),
            leftPopup.leadingAnchor.constraint(equalTo: pickerBar.leadingAnchor, constant: DesignTokens.Space.s2),
            leftPopup.trailingAnchor.constraint(equalTo: pickerBar.centerXAnchor, constant: -DesignTokens.Space.s1),

            rightCaption.topAnchor.constraint(equalTo: pickerBar.topAnchor, constant: DesignTokens.Space.s1),
            rightCaption.leadingAnchor.constraint(equalTo: pickerBar.centerXAnchor, constant: DesignTokens.Space.s2),

            rightPopup.topAnchor.constraint(equalTo: rightCaption.bottomAnchor, constant: DesignTokens.Space.s1),
            rightPopup.leadingAnchor.constraint(equalTo: pickerBar.centerXAnchor, constant: DesignTokens.Space.s1),
            rightPopup.trailingAnchor.constraint(equalTo: pickerBar.trailingAnchor, constant: -DesignTokens.Space.s2),

            pickerDivider.topAnchor.constraint(equalTo: pickerBar.bottomAnchor),
            pickerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            pickerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            pickerDivider.heightAnchor.constraint(equalToConstant: 1),

            textScrollView.topAnchor.constraint(equalTo: pickerDivider.bottomAnchor),
            textScrollView.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            textScrollView.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            textScrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footer.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: cardBackdrop.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s8 + DesignTokens.Space.s2),

            footerMetaLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: DesignTokens.Space.s3),
            footerMetaLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            copyButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -DesignTokens.Space.s3),
            copyButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            pinButton.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -DesignTokens.Space.s2),
            pinButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
    }

    func present(
        candidates: [Candidate],
        leftIndex: Int,
        rightIndex: Int,
        locale: ThemeLocaleService
    ) {
        self.candidates = candidates
        self.currentLocale = locale
        self.semanticJson = true
        self.lastResult = nil

        titleLabel.stringValue = locale.str(L10n.Dev.diffTitle)
        leftCaption.stringValue = locale.str(L10n.Dev.diffLeftLabel)
        rightCaption.stringValue = locale.str(L10n.Dev.diffRightLabel)
        swapButton.toolTip = locale.str(L10n.Dev.diffSwap)
        pinButton.title = locale.str(L10n.Clipboard.pinText)
        copyButton.title = locale.str(L10n.Dev.diffCopy)

        leftPopup.removeAllItems()
        rightPopup.removeAllItems()
        for c in candidates {
            leftPopup.addItem(withTitle: c.label)
            rightPopup.addItem(withTitle: c.label)
        }
        if leftIndex >= 0 && leftIndex < candidates.count {
            leftPopup.selectItem(at: leftIndex)
        }
        if rightIndex >= 0 && rightIndex < candidates.count {
            rightPopup.selectItem(at: rightIndex)
        }

        triggerDiff()
    }

    func focusDocument() {
        window?.makeFirstResponder(textView)
    }

    func clear() {
        currentInput = nil
        copyButton.isEnabled = false
        pinButton.isEnabled = false
        diffGeneration &+= 1
        candidates.removeAll()
        lastResult = nil
        leftPopup.removeAllItems()
        rightPopup.removeAllItems()
        textView.textStorage?.setAttributedString(NSAttributedString(string: ""))
        semanticButton.isHidden = true
        statsLabel.stringValue = ""
        footerMetaLabel.stringValue = ""
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        scrimView.layer?.backgroundColor = DesignTokens.Theme.Diff.scrim.cgColor(isDark: isDark)
        cardBackdrop.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        headerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        pickerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        footerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        pickerBar.layer?.backgroundColor = DesignTokens.Theme.Surface.raised.cgColor(isDark: isDark)
        if let result = lastResult, let locale = currentLocale {
            render(result: result, locale: locale)
        }
    }

    private func triggerDiff() {
        let lIdx = leftPopup.indexOfSelectedItem
        let rIdx = rightPopup.indexOfSelectedItem
        guard lIdx >= 0, lIdx < candidates.count, rIdx >= 0, rIdx < candidates.count else { return }

        let leftCand = candidates[lIdx]
        let rightCand = candidates[rIdx]
        diffGeneration &+= 1
        let gen = diffGeneration
        currentInput = nil
        lastResult = nil
        copyButton.isEnabled = false
        pinButton.isEnabled = false
        semanticButton.isHidden = true
        textView.string = ""
        statsLabel.stringValue = currentLocale?.str(L10n.Dev.diffLoading) ?? ""
        statsLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        statsLabel.layer?.backgroundColor = nil
        footerMetaLabel.stringValue = ""
        let semantic = semanticJson

        guard let resolve = onResolveContent else { return }
        resolve(leftCand.id, leftCand.previewContent, leftCand.isTruncated) { [weak self] leftText in
            guard let self, self.diffGeneration == gen else { return }
            guard let leftText else { self.failDiff(); return }
            resolve(rightCand.id, rightCand.previewContent, rightCand.isTruncated) { [weak self] rightText in
                guard let self, self.diffGeneration == gen else { return }
                guard let rightText else { self.failDiff(); return }
                let input = ClipboardDiffInput(left: leftText, right: rightText, semantic: semantic)
                self.onRunDiff?(input) { [weak self] response in
                    guard let self, self.diffGeneration == gen, let locale = self.currentLocale else { return }
                    switch response {
                    case .success(let result):
                        self.currentInput = input
                        self.lastResult = result
                        self.render(result: result, locale: locale)
                        self.copyButton.isEnabled = true
                        self.pinButton.isEnabled = true
                    case .failure(let error):
                        self.failDiff(limit: error.localizedDescription == "diff_limit")
                    }
                }
            }
        }
    }

    private func failDiff(limit: Bool = false) {
        statsLabel.stringValue = ""
        onFeedback?(.diffFailed(limit: limit))
    }

    private func render(result: TextDiffResult, locale: ThemeLocaleService) {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        if result.identical {
            statsLabel.stringValue = " \(locale.str(L10n.Dev.diffIdentical)) "
            statsLabel.textColor = DesignTokens.Theme.Status.success.dynamic
            statsLabel.layer?.backgroundColor = DesignTokens.Theme.Status.successSoft.cgColor(isDark: isDark)
        } else {
            statsLabel.stringValue = " +\(result.added_lines)  -\(result.removed_lines) "
            statsLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
            statsLabel.layer?.backgroundColor = DesignTokens.Theme.Control.keycap.cgColor(isDark: isDark)
        }

        if result.can_semantic_json {
            semanticButton.isHidden = false
            let title = result.semantic_json_applied
                ? locale.str(L10n.Dev.diffSemanticJson)
                : locale.str(L10n.Dev.diffRawText)
            semanticButton.title = "  \(title)  "
            semanticButton.contentTintColor = result.semantic_json_applied
                ? DesignTokens.Theme.Accent.fg.dynamic
                : DesignTokens.Theme.Text.secondary.dynamic
            semanticButton.layer?.backgroundColor = result.semantic_json_applied
                ? DesignTokens.Theme.Accent.soft.cgColor(isDark: isDark)
                : DesignTokens.Theme.Control.track.cgColor(isDark: isDark)
            semanticButton.layer?.borderColor = result.semantic_json_applied
                ? DesignTokens.Theme.Accent.fg.cgColor(isDark: isDark)
                : DesignTokens.Theme.Border.hairline.cgColor(isDark: isDark)
        } else {
            semanticButton.isHidden = true
        }

        let count = result.added_lines + result.removed_lines + result.unchanged_lines
        footerMetaLabel.stringValue = "\(count) \(locale.str(L10n.Dev.diffLines)) · Esc"

        let font = DesignTokens.TypeScale.mono.font
        let boldFont = NSFont.monospacedSystemFont(ofSize: DesignTokens.TypeScale.mono.size, weight: .bold)
        let primaryColor = DesignTokens.Theme.Text.primary.dynamic
        let mutedColor = DesignTokens.Theme.Text.tertiary.dynamic
        let addedLineBg = DesignTokens.Theme.Diff.added.dynamic
        let addedInlineBg = DesignTokens.Theme.Diff.insert.dynamic
        let removedLineBg = DesignTokens.Theme.Diff.removed.dynamic
        let removedInlineBg = DesignTokens.Theme.Diff.delete.dynamic
        let addedGutterFg = DesignTokens.Theme.Diff.positive.dynamic
        let removedGutterFg = DesignTokens.Theme.Diff.negative.dynamic

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = DesignTokens.Space.s1

        let attributed = NSMutableAttributedString(string: "")
        if result.truncated {
            attributed.append(NSAttributedString(string: locale.str(L10n.Dev.diffPartial) + "\n",
                attributes: [.font: DesignTokens.TypeScale.caption.font, .foregroundColor: primaryColor]))
        }
        let visibleLines = result.lines
        for (idx, line) in visibleLines.enumerated() {
            let isAdded = line.kind == "added"
            let isRemoved = line.kind == "removed"
            let rowBg: NSColor? = isAdded ? addedLineBg : (isRemoved ? removedLineBg : nil)

            let lNum = line.left_line.map { String(format: "%3d", $0) } ?? "   "
            let rNum = line.right_line.map { String(format: "%3d", $0) } ?? "   "
            var numAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: mutedColor,
                .paragraphStyle: paragraphStyle
            ]
            if let rowBg { numAttrs[.backgroundColor] = rowBg }
            attributed.append(NSAttributedString(string: "\(lNum) \(rNum) ", attributes: numAttrs))

            let marker = isAdded ? "+ " : (isRemoved ? "- " : "  ")
            var markerAttrs: [NSAttributedString.Key: Any] = [
                .font: boldFont,
                .foregroundColor: isAdded ? addedGutterFg : (isRemoved ? removedGutterFg : mutedColor),
                .paragraphStyle: paragraphStyle
            ]
            if let rowBg { markerAttrs[.backgroundColor] = rowBg }
            attributed.append(NSAttributedString(string: marker, attributes: markerAttrs))

            if !line.spans.isEmpty {
                for span in line.spans {
                    var spanAttrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: primaryColor,
                        .paragraphStyle: paragraphStyle
                    ]
                    if span.changed {
                        spanAttrs[.backgroundColor] = isAdded ? addedInlineBg : removedInlineBg
                    } else if let rowBg {
                        spanAttrs[.backgroundColor] = rowBg
                    }
                    attributed.append(NSAttributedString(string: span.text, attributes: spanAttrs))
                }
            } else if !line.text.isEmpty {
                var textAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraphStyle
                ]
                if let rowBg { textAttrs[.backgroundColor] = rowBg }
                attributed.append(NSAttributedString(string: line.text, attributes: textAttrs))
            }

            if idx + 1 < visibleLines.count {
                var nlAttrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraphStyle]
                if let rowBg { nlAttrs[.backgroundColor] = rowBg }
                attributed.append(NSAttributedString(string: "\n", attributes: nlAttrs))
            }
        }

        textView.textStorage?.setAttributedString(attributed)
        textView.scrollToBeginningOfDocument(nil)
    }

    @objc private func handleScrimClick() { onClose?() }
    @objc private func handleClose() { onClose?() }

    @objc private func handleTargetChanged() {
        triggerDiff()
    }

    @objc private func handleSwap() {
        let l = leftPopup.indexOfSelectedItem
        let r = rightPopup.indexOfSelectedItem
        guard l >= 0, r >= 0 else { return }
        leftPopup.selectItem(at: r)
        rightPopup.selectItem(at: l)
        triggerDiff()
    }

    @objc private func handleToggleSemantic() {
        semanticJson.toggle()
        triggerDiff()
    }

    @objc private func handleCopyPatch() { exportPatch(pin: false) }
    @objc private func handlePinPatch() { exportPatch(pin: true) }

    private func exportPatch(pin: Bool) {
        guard let input = currentInput, let onMakePatch else { return }
        let generation = diffGeneration
        copyButton.isEnabled = false
        pinButton.isEnabled = false
        onMakePatch(input) { [weak self] patch in
            guard let self, self.diffGeneration == generation else { return }
            guard let patch, !patch.isEmpty else {
                self.copyButton.isEnabled = true
                self.pinButton.isEnabled = true
                self.onFeedback?(.diffFailed(limit: false))
                return
            }
            if pin {
                self.onPinPatch?(patch)
            } else {
                self.onCopyPatch?(patch) { [weak self] copied in
                    guard let self, self.diffGeneration == generation else { return }
                    self.copyButton.isEnabled = true
                    self.pinButton.isEnabled = true
                    self.onFeedback?(copied ? .diffCopied : .diffCopyFailed)
                }
            }
        }
    }
}
