import AppKit

/// In-panel "Edit & Paste / Snippet Note" overlay (opened with ⌘E). Mirrors QuickPreviewOverlayView's chrome.
final class ClipboardEditOverlayView: NSView {
    var onCancel: (() -> Void)?
    var onConfirm: ((String) -> Void)?
    var onSaveSnippet: ((_ note: String, _ content: String?) -> Void)?

    private let scrimView = NSView()
    private let cardBackdrop = NSVisualEffectView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let descLabel = NSTextField(labelWithString: "")
    private let headerDivider = NSView()
    private let noteContainer = NSView()
    private let noteLabel = NSTextField(labelWithString: "")
    private let noteField = NSTextField()
    private let placeholderHintLabel = NSTextField(labelWithString: "")
    private let noteDivider = NSView()
    private let footerDivider = NSView()
    private let textScrollView = NSScrollView()
    private let textView = EditKeyTextView()
    private let hintLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton()
    private let saveSnippetButton = NSButton()
    private let confirmButton = NSButton()
    private var isTextReady = false
    private var expandedBottom: NSLayoutConstraint!
    private var compactCenter: NSLayoutConstraint!
    private var compactEditorHeight: NSLayoutConstraint!
    private var noteBottomWithHint: NSLayoutConstraint!
    private var noteBottomWithoutHint: NSLayoutConstraint!
    private var contentHint = ""
    private var contentUnavailableHint = ""
    private var isTextEditable: Bool = true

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
        cardBackdrop.layer?.cornerRadius = 12
        cardBackdrop.layer?.cornerCurve = .continuous
        cardBackdrop.layer?.borderWidth = 1
        cardBackdrop.layer?.masksToBounds = true
        cardBackdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardBackdrop)

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        descLabel.font = .systemFont(ofSize: 11)
        descLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        descLabel.lineBreakMode = .byTruncatingTail
        descLabel.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(titleLabel)
        header.addSubview(descLabel)
        cardBackdrop.addSubview(header)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(headerDivider)

        noteContainer.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        noteLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        noteLabel.translatesAutoresizingMaskIntoConstraints = false

        noteField.isBordered = true
        noteField.bezelStyle = .roundedBezel
        noteField.font = .systemFont(ofSize: 12)
        noteField.target = self
        noteField.action = #selector(handleNoteFieldAction)
        noteField.translatesAutoresizingMaskIntoConstraints = false

        placeholderHintLabel.font = .systemFont(ofSize: 10.5)
        placeholderHintLabel.textColor = DesignTokens.Theme.Text.tertiary.dynamic
        placeholderHintLabel.lineBreakMode = .byTruncatingTail
        placeholderHintLabel.translatesAutoresizingMaskIntoConstraints = false

        noteContainer.addSubview(noteLabel)
        noteContainer.addSubview(noteField)
        noteContainer.addSubview(placeholderHintLabel)
        cardBackdrop.addSubview(noteContainer)

        noteDivider.wantsLayer = true
        noteDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(noteDivider)

        textScrollView.drawsBackground = false
        textScrollView.hasVerticalScroller = true
        textScrollView.autohidesScrollers = true
        textScrollView.borderType = .noBorder
        textScrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textColor = DesignTokens.Theme.Text.primary.dynamic
        textView.insertionPointColor = DesignTokens.Theme.Accent.fg.dynamic
        textView.textContainerInset = NSSize(width: 10, height: 12)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.onCancel = { [weak self] in self?.onCancel?() }
        textView.onConfirm = { [weak self] in self?.handleConfirmTap() }
        textScrollView.documentView = textView
        cardBackdrop.addSubview(textScrollView)

        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(footerDivider)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = DesignTokens.Theme.Text.tertiary.dynamic
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(handleCancelTap)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        saveSnippetButton.bezelStyle = .rounded
        saveSnippetButton.controlSize = .small
        saveSnippetButton.target = self
        saveSnippetButton.action = #selector(handleSaveSnippetTap)
        saveSnippetButton.translatesAutoresizingMaskIntoConstraints = false

        confirmButton.bezelStyle = .rounded
        confirmButton.controlSize = .small
        confirmButton.bezelColor = DesignTokens.Theme.Accent.fill.dynamic
        confirmButton.target = self
        confirmButton.action = #selector(handleConfirmTap)
        confirmButton.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(hintLabel)
        let actionRow = NSStackView(views: [cancelButton, saveSnippetButton, confirmButton])
        actionRow.spacing = DesignTokens.Space.s2
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(actionRow)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cardBackdrop.addSubview(footer)

        expandedBottom = cardBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DesignTokens.Space.s4)
        compactCenter = cardBackdrop.centerYAnchor.constraint(equalTo: centerYAnchor)
        compactEditorHeight = textScrollView.heightAnchor.constraint(equalToConstant: 0)
        noteBottomWithHint = noteContainer.bottomAnchor.constraint(equalTo: placeholderHintLabel.bottomAnchor, constant: DesignTokens.Space.s2)
        noteBottomWithoutHint = noteContainer.bottomAnchor.constraint(equalTo: noteField.bottomAnchor, constant: DesignTokens.Space.s2)

        let preferredTop = cardBackdrop.topAnchor.constraint(equalTo: topAnchor, constant: DesignTokens.Space.s4)
        preferredTop.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scrimView.topAnchor.constraint(equalTo: topAnchor),
            scrimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrimView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrimView.bottomAnchor.constraint(equalTo: bottomAnchor),

            cardBackdrop.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: DesignTokens.Space.s4),
            cardBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            cardBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            expandedBottom,
            preferredTop,

            header.topAnchor.constraint(equalTo: cardBackdrop.topAnchor),
            header.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 52),

            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            titleLabel.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            descLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            descLabel.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            descLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),

            headerDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            noteContainer.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            noteContainer.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            noteContainer.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            noteBottomWithHint,

            noteLabel.leadingAnchor.constraint(equalTo: noteContainer.leadingAnchor, constant: 14),
            noteLabel.centerYAnchor.constraint(equalTo: noteField.centerYAnchor),
            noteField.leadingAnchor.constraint(equalTo: noteLabel.trailingAnchor, constant: 8),
            noteField.trailingAnchor.constraint(equalTo: noteContainer.trailingAnchor, constant: -14),
            noteField.topAnchor.constraint(equalTo: noteContainer.topAnchor, constant: DesignTokens.Space.s2),
            placeholderHintLabel.leadingAnchor.constraint(equalTo: noteContainer.leadingAnchor, constant: 14),
            placeholderHintLabel.trailingAnchor.constraint(equalTo: noteContainer.trailingAnchor, constant: -14),
            placeholderHintLabel.topAnchor.constraint(equalTo: noteField.bottomAnchor, constant: 4),

            noteDivider.topAnchor.constraint(equalTo: noteContainer.bottomAnchor),
            noteDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            noteDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            noteDivider.heightAnchor.constraint(equalToConstant: 1),

            textScrollView.topAnchor.constraint(equalTo: noteDivider.bottomAnchor),
            textScrollView.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor, constant: 4),
            textScrollView.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor, constant: -4),
            textScrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footer.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: cardBackdrop.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 40),

            hintLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            hintLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: actionRow.leadingAnchor, constant: -DesignTokens.Space.s2),
            actionRow.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -DesignTokens.Space.s3),
            actionRow.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
    }

    func present(text: String?, note: String?, isCode: Bool, allowTextEdit: Bool, locale: ThemeLocaleService) {
        isTextEditable = allowTextEdit
        isTextReady = allowTextEdit && text != nil
        if allowTextEdit {
            NSLayoutConstraint.deactivate([compactCenter, compactEditorHeight, noteBottomWithoutHint])
            NSLayoutConstraint.activate([expandedBottom, noteBottomWithHint])
        } else {
            NSLayoutConstraint.deactivate([expandedBottom, noteBottomWithHint])
            NSLayoutConstraint.activate([compactCenter, compactEditorHeight, noteBottomWithoutHint])
        }
        titleLabel.stringValue = locale.str(allowTextEdit ? L10n.Clipboard.editTitle : L10n.Clipboard.snippetNoteTitle)
        descLabel.stringValue = locale.str(allowTextEdit ? L10n.Clipboard.editDesc : L10n.Clipboard.snippetNoteDescription)
        noteLabel.stringValue = locale.str(L10n.Clipboard.snippetNoteLabel)
        noteField.placeholderString = locale.str(L10n.Clipboard.snippetNotePlaceholder)
        noteField.stringValue = note ?? ""
        contentHint = locale.str(L10n.Clipboard.snippetPlaceholderHint)
        contentUnavailableHint = locale.str(L10n.Clipboard.snippetContentUnavailable)
        placeholderHintLabel.stringValue = isTextReady ? contentHint : locale.str(L10n.Clipboard.snippetContentLoading)
        placeholderHintLabel.isHidden = !allowTextEdit
        hintLabel.stringValue = allowTextEdit ? locale.str(L10n.Clipboard.editHint) : ""
        cancelButton.title = locale.str(L10n.Clipboard.editCancel)
        saveSnippetButton.title = locale.str(isTextReady ? L10n.Clipboard.snippetSave : L10n.Clipboard.snippetSaveNote)
        confirmButton.title = locale.str(L10n.Clipboard.editConfirm)
        confirmButton.isHidden = !allowTextEdit
        textScrollView.isHidden = !allowTextEdit

        confirmButton.isEnabled = isTextReady
        textView.isEditable = isTextReady
        textView.string = text ?? ""
        textView.font = isCode
            ? .monospacedSystemFont(ofSize: 12, weight: .regular)
            : .systemFont(ofSize: 13)
        textView.undoManager?.removeAllActions()
        let end = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: end, length: 0))
        textView.scrollRangeToVisible(NSRange(location: end, length: 0))
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isHidden, let window = self.window else { return }
            window.makeFirstResponder(self.isTextEditable ? self.textView : self.noteField)
        }
    }

    func setLoadedText(_ full: String?, locale: ThemeLocaleService) {
        guard let full else {
            placeholderHintLabel.stringValue = contentUnavailableHint
            return
        }
        textView.string = full
        textView.setSelectedRange(NSRange(location: (full as NSString).length, length: 0))
        isTextReady = true
        textView.isEditable = true
        confirmButton.isEnabled = true
        placeholderHintLabel.stringValue = contentHint
        saveSnippetButton.title = locale.str(L10n.Clipboard.snippetSave)
    }

    func clear() {
        isTextReady = false
        noteField.stringValue = ""
        textView.string = ""
        textView.undoManager?.removeAllActions()
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        scrimView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        cardBackdrop.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        headerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        noteDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        footerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        titleLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
        descLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        noteLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        placeholderHintLabel.textColor = DesignTokens.Theme.Text.tertiary.dynamic
        hintLabel.textColor = DesignTokens.Theme.Text.tertiary.dynamic
        textView.textColor = DesignTokens.Theme.Text.primary.dynamic
        textView.insertionPointColor = DesignTokens.Theme.Accent.fg.dynamic
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    @objc private func handleNoteFieldAction() {
        if !isTextEditable {
            handleSaveSnippetTap()
        }
    }

    @objc private func handleScrimClick() {
        onCancel?()
    }

    @objc private func handleCancelTap() {
        onCancel?()
    }

    @objc private func handleSaveSnippetTap() {
        onSaveSnippet?(noteField.stringValue, isTextReady ? textView.string : nil)
    }

    @objc private func handleConfirmTap() {
        guard isTextReady else { return }
        onConfirm?(textView.string)
    }
}

/// NSTextView that routes Esc to cancel and ⌘↩ to confirm.
private final class EditKeyTextView: NSTextView {
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.contains(.command) {
                onConfirm?()
                return
            }
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
