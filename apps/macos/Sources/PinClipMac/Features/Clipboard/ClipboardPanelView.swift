import AppKit
import Combine

/// 100% pure AppKit Clipboard popup panel view (zero SwiftUI / AttributeGraph / Metal overhead).
/// Keeps daily Clipboard + Screenshot usage completely free of SwiftUI framework residency while
/// matching the visual polish, keyboard navigation, and Quick Look preview of the panel.
final class ClipboardPanelNSView: NSView, NSTextFieldDelegate {

    private weak var vm: ClipboardViewModel?
    private let locale: ThemeLocaleService
    private var cancellables = Set<AnyCancellable>()
    private var isUpdatingSearchFieldProgrammatically = false

    // Chrome & containers
    private let backdropView = NSVisualEffectView()
    private let borderOverlayView = PassThroughBorderView()
    private let searchContainer = NSView()
    private let searchFocusLine = NSView()
    private let searchIconView = NSImageView()
    private let searchField = NSTextField()
    private let clearQueryButton = NSButton()
    private let escHintPill = KeycapPillView(text: "Esc")

    private let filterContainer = NSView()
    private let filterPillGroup = NSView()
    private var filterButtons: [String: FilterPillButton] = [:]
    private let countPill = CountBadgeView()

    /// ⭐2 The single aurora block that slides between filter chips.
    private let filterIndicator = AuroraIndicatorLayer(style: .pill)
    private var currentFilter = "all"
    private var lastFilterIndicatorTarget: CGRect = .zero

    private let topDivider = NSView()
    private let bottomDivider = NSView()

    private let contentHost = NSView()
    private var listView: ClipboardListContainerView!
    private let emptyStateView = PinEmptyStateView()
    private let hudToast = PinHUDAppKitView()

    private let footerContainer = NSView()
    private let footerPasteHint = FooterHintView(key: "↵")
    private let footerQuickHint = FooterHintView(key: "⌘1-9")
    private let footerLookHint = FooterHintView(key: "⌘Y")
    private let footerFilterHint = FooterHintView(key: "⌃Tab")
    private let pasteStackButton = NSButton()
    private let clearUnpinnedButton = NSButton()

    private let previewOverlay = QuickPreviewOverlayView()
    private let editOverlay = ClipboardEditOverlayView()
    private let diffOverlay = ClipboardDiffOverlayView()
    private var editSession = UUID()
    private var editingItemId: Int64?

    init(frame: NSRect, vm: ClipboardViewModel, locale: ThemeLocaleService) {
        self.vm = vm
        self.locale = locale
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.window
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        setupBackdrop()
        setupSearchHeader()
        setupFilterBar()
        setupContentArea()
        setupFooterBar()
        setupPreviewOverlay()
        setupEditOverlay()
        setupDiffOverlay()
        setupBorderOverlay()
        layoutHierarchy()
        applyDynamicColors()
        refreshLocalizedStrings()
        bindViewModel()
        syncAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        teardown()
    }

    func focusSearchField() {
        guard vm?.isDiffOpen != true else { return }
        window?.makeFirstResponder(searchField)
    }

    var isSearchFocused: Bool { searchField.currentEditor() != nil || window?.firstResponder === searchField }
    var isTableFocused: Bool { listView.isTableFocused }

    func teardown() {
        cancellables.removeAll()
        vm?.onColdStartLoaded = nil
        vm?.onNewItemsArrived = nil
        vm?.onAnimateDelete = nil
        vm?.onAnimatePaste = nil
        vm?.onFeedback = nil
        vm?.onRequestEdit = nil
        vm?.onCancelEdit = nil
        vm?.onRequestDiff = nil
        vm?.onCancelDiff = nil
        searchField.delegate = nil
        listView?.teardown()
        hudToast.dismiss()
        previewOverlay.clear()
        editOverlay.clear()
        diffOverlay.clear()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicColors()
    }

    // MARK: - View Construction

    private func setupBackdrop() {
        backdropView.material = .popover
        backdropView.blendingMode = .behindWindow
        backdropView.state = .active
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdropView)
    }

    private func setupSearchHeader() {
        searchContainer.wantsLayer = true
        searchContainer.translatesAutoresizingMaskIntoConstraints = false

        searchIconView.image = NSImage(systemSymbolName: PinClipIcons.search, accessibilityDescription: nil)
        searchIconView.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        searchIconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        searchIconView.translatesAutoresizingMaskIntoConstraints = false

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 14)
        searchField.textColor = DesignTokens.Theme.Text.primary.dynamic
        searchField.lineBreakMode = .byTruncatingTail
        searchField.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        clearQueryButton.isBordered = false
        clearQueryButton.bezelStyle = .regularSquare
        clearQueryButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        clearQueryButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        clearQueryButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        clearQueryButton.target = self
        clearQueryButton.action = #selector(handleClearQuery)
        clearQueryButton.isHidden = true
        clearQueryButton.translatesAutoresizingMaskIntoConstraints = false

        escHintPill.translatesAutoresizingMaskIntoConstraints = false

        searchFocusLine.wantsLayer = true
        searchFocusLine.alphaValue = 0
        searchFocusLine.translatesAutoresizingMaskIntoConstraints = false

        searchContainer.addSubview(searchIconView)
        searchContainer.addSubview(searchField)
        searchContainer.addSubview(clearQueryButton)
        searchContainer.addSubview(escHintPill)
        searchContainer.addSubview(searchFocusLine)
        addSubview(searchContainer)
    }

    private func setupFilterBar() {
        filterContainer.translatesAutoresizingMaskIntoConstraints = false

        filterPillGroup.wantsLayer = true
        // Concentric radii: track radius = indicator radius + stack edge inset (2.5).
        filterPillGroup.layer?.cornerRadius = DesignTokens.Radius.control + 2.5
        filterPillGroup.layer?.cornerCurve = .continuous
        filterPillGroup.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2.5, left: 2.5, bottom: 2.5, right: 2.5)
        stack.translatesAutoresizingMaskIntoConstraints = false

        for tag in ClipboardViewModel.filterOrder {
            let btn = FilterPillButton(filterTag: tag)
            btn.target = self
            btn.action = #selector(handleFilterTap(_:))
            filterButtons[tag] = btn
            stack.addArrangedSubview(btn)
        }

        filterPillGroup.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: filterPillGroup.topAnchor),
            stack.bottomAnchor.constraint(equalTo: filterPillGroup.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: filterPillGroup.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: filterPillGroup.trailingAnchor)
        ])

        // Installed at index 0 so chip titles stay readable above the aurora pill.
        filterIndicator.applyColors(isDark: ThemeColor.isDark(effectiveAppearance))
        filterIndicator.install(into: filterPillGroup.layer!, at: 0)

        countPill.translatesAutoresizingMaskIntoConstraints = false

        filterContainer.addSubview(filterPillGroup)
        filterContainer.addSubview(countPill)
        addSubview(filterContainer)
    }

    private func setupContentArea() {
        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topDivider)

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentHost)

        listView = ClipboardListContainerView(actions: makeTableActions())
        listView.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(listView)

        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.isHidden = true
        contentHost.addSubview(emptyStateView)

        hudToast.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            listView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            listView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            listView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            listView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

            emptyStateView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor)
        ])

        bottomDivider.wantsLayer = true
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomDivider)
    }

    private func setupFooterBar() {
        footerContainer.wantsLayer = true
        footerContainer.translatesAutoresizingMaskIntoConstraints = false

        let hintsStack = NSStackView(views: [footerPasteHint, footerQuickHint, footerLookHint, footerFilterHint])
        hintsStack.orientation = .horizontal
        hintsStack.spacing = 8
        hintsStack.alignment = .centerY
        hintsStack.translatesAutoresizingMaskIntoConstraints = false

        pasteStackButton.isBordered = false
        pasteStackButton.bezelStyle = .regularSquare
        pasteStackButton.font = .systemFont(ofSize: 11, weight: .medium)
        pasteStackButton.image = NSImage(systemSymbolName: PinClipIcons.pasteStack, accessibilityDescription: nil)
        pasteStackButton.imagePosition = .imageLeading
        pasteStackButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        pasteStackButton.contentTintColor = DesignTokens.Theme.Accent.fg.dynamic
        pasteStackButton.target = self
        pasteStackButton.action = #selector(handleStartPasteStack)
        pasteStackButton.translatesAutoresizingMaskIntoConstraints = false

        clearUnpinnedButton.isBordered = false
        clearUnpinnedButton.bezelStyle = .regularSquare
        clearUnpinnedButton.font = .systemFont(ofSize: 11)
        clearUnpinnedButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        clearUnpinnedButton.target = self
        clearUnpinnedButton.action = #selector(handleClearUnpinned)
        clearUnpinnedButton.translatesAutoresizingMaskIntoConstraints = false

        footerContainer.addSubview(hintsStack)
        footerContainer.addSubview(pasteStackButton)
        footerContainer.addSubview(clearUnpinnedButton)
        addSubview(footerContainer)

        NSLayoutConstraint.activate([
            hintsStack.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 12),
            hintsStack.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            clearUnpinnedButton.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -12),
            clearUnpinnedButton.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            pasteStackButton.trailingAnchor.constraint(equalTo: clearUnpinnedButton.leadingAnchor, constant: -10),
            pasteStackButton.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            hintsStack.trailingAnchor.constraint(lessThanOrEqualTo: pasteStackButton.leadingAnchor, constant: -8)
        ])
    }

    private func setupPreviewOverlay() {
        previewOverlay.isHidden = true
        previewOverlay.translatesAutoresizingMaskIntoConstraints = false
        previewOverlay.onClose = { [weak self] in
            self?.vm?.closePreview()
        }
        previewOverlay.onTranslate = { [weak self] item in
            self?.vm?.translate(item: item)
        }
        previewOverlay.onAnnotateImage = { [weak self] item in
            self?.vm?.annotateImage(item: item)
        }
        previewOverlay.onPaste = { [weak self] item in
            self?.vm?.paste(item: item)
        }
        previewOverlay.onPasteText = { [weak self] text in
            self?.vm?.pasteEditedText(text)
        }
        previewOverlay.onCopyText = { [weak self] text in
            self?.vm?.copyTransformedText(text)
        }
        previewOverlay.onPinText = { [weak self] text, isCode in
            self?.vm?.pinTextToScreen(text, isCode: isCode)
        }
        previewOverlay.onPinQr = { [weak self] text, id in
            self?.vm?.pinQrToScreen(text, id: id)
        }
        previewOverlay.onDiff = { [weak self] row in
            self?.vm?.closePreview()
            self?.beginDiff(anchor: row)
        }
        addSubview(previewOverlay)
    }

    private func setupEditOverlay() {
        editOverlay.isHidden = true
        editOverlay.translatesAutoresizingMaskIntoConstraints = false
        editOverlay.onCancel = { [weak self] in
            self?.cancelEdit()
        }
        editOverlay.onConfirm = { [weak self] text in
            self?.confirmEdit(text: text)
        }
        editOverlay.onSaveSnippet = { [weak self] note, content in
            self?.saveSnippetEdit(note: note, content: content)
        }
        addSubview(editOverlay)
    }

    private func setupDiffOverlay() {
        diffOverlay.isHidden = true
        diffOverlay.translatesAutoresizingMaskIntoConstraints = false
        diffOverlay.onClose = { [weak self] in
            self?.cancelDiff()
        }
        diffOverlay.onCopyPatch = { [weak self] patch, done in
            self?.vm?.copyDiffPatch(patch, completion: done)
        }
        diffOverlay.onMakePatch = { [weak self] input, done in
            self?.vm?.makeDiffPatch(input, completion: done)
        }
        diffOverlay.onFeedback = { [weak self] event in
            self?.handleFeedback(event)
        }
        diffOverlay.onPinPatch = { [weak self] patch in
            self?.hideDiffOverlayIfNeeded()
            self?.vm?.pinTextToScreen(patch, isCode: true)
        }
        diffOverlay.onResolveContent = { [weak self] id, fallback, truncated, done in
            self?.vm?.loadFullContent(id: id, fallback: fallback, isTruncated: truncated, completion: done)
        }
        diffOverlay.onRunDiff = { [weak self] input, done in
            self?.vm?.runDiff(input, completion: done)
        }
        addSubview(diffOverlay)
        // Keep copy and error feedback visible above both overlays.
        addSubview(hudToast)
        NSLayoutConstraint.activate([
            hudToast.centerXAnchor.constraint(equalTo: centerXAnchor),
            hudToast.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -DesignTokens.Space.s3)
        ])
    }

    private func setupBorderOverlay() {
        borderOverlayView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(borderOverlayView)
    }

    private func layoutHierarchy() {
        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            borderOverlayView.topAnchor.constraint(equalTo: topAnchor),
            borderOverlayView.leadingAnchor.constraint(equalTo: leadingAnchor),
            borderOverlayView.trailingAnchor.constraint(equalTo: trailingAnchor),
            borderOverlayView.bottomAnchor.constraint(equalTo: bottomAnchor),

            // Search header
            searchContainer.topAnchor.constraint(equalTo: topAnchor),
            searchContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            searchContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            searchContainer.heightAnchor.constraint(equalToConstant: 44),

            searchIconView.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 14),
            searchIconView.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchIconView.widthAnchor.constraint(equalToConstant: 16),
            searchIconView.heightAnchor.constraint(equalToConstant: 16),

            searchField.leadingAnchor.constraint(equalTo: searchIconView.trailingAnchor, constant: 9),
            searchField.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: escHintPill.leadingAnchor, constant: -8),

            clearQueryButton.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -14),
            clearQueryButton.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            clearQueryButton.widthAnchor.constraint(equalToConstant: 18),
            clearQueryButton.heightAnchor.constraint(equalToConstant: 18),

            escHintPill.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -14),
            escHintPill.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),

            searchFocusLine.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 12),
            searchFocusLine.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -12),
            searchFocusLine.bottomAnchor.constraint(equalTo: searchContainer.bottomAnchor),
            searchFocusLine.heightAnchor.constraint(equalToConstant: 1.5),

            // Filter bar
            filterContainer.topAnchor.constraint(equalTo: searchContainer.bottomAnchor),
            filterContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            filterContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            filterContainer.heightAnchor.constraint(equalToConstant: 38),

            filterPillGroup.leadingAnchor.constraint(equalTo: filterContainer.leadingAnchor, constant: 12),
            filterPillGroup.centerYAnchor.constraint(equalTo: filterContainer.centerYAnchor),

            countPill.trailingAnchor.constraint(equalTo: filterContainer.trailingAnchor, constant: -12),
            countPill.centerYAnchor.constraint(equalTo: filterContainer.centerYAnchor),

            // Dividers & content
            topDivider.topAnchor.constraint(equalTo: filterContainer.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            contentHost.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),

            // Footer
            footerContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            footerContainer.heightAnchor.constraint(equalToConstant: 32),

            // Preview overlay
            previewOverlay.topAnchor.constraint(equalTo: topAnchor),
            previewOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            previewOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            // Edit & Paste overlay
            editOverlay.topAnchor.constraint(equalTo: topAnchor),
            editOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            editOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            editOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            // Diff overlay
            diffOverlay.topAnchor.constraint(equalTo: topAnchor),
            diffOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            diffOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            diffOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private func makeTableActions() -> ClipboardTableActions {
        ClipboardTableActions(
            onSelect: { [weak self] id in self?.vm?.selectedId = id },
            onPaste: { [weak self] item in self?.vm?.paste(item: item) },
            onPreview: { [weak self] row in self?.vm?.openPreview(for: row) },
            onOpenURL: { [weak self] url in self?.vm?.openURL(url) },
            onPin: { [weak self] item in self?.vm?.togglePin(item: item) },
            onTranslate: { [weak self] item in self?.vm?.translate(item: item) },
            onAnnotateImage: { [weak self] item in self?.vm?.annotateImage(item: item) },
            onDelete: { [weak self] item in self?.vm?.delete(item: item) },
            onEdit: { [weak self] row in self?.beginEdit(row: row) },
            onRequestFullText: { [weak self] item in self?.vm?.fullTextForDrag(item: item) }
        )
    }

    // MARK: - Combine Bindings (Zero SwiftUI)

    private func bindViewModel() {
        guard let vm else { return }

        vm.$rows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncListAndCounts()
            }
            .store(in: &cancellables)

        vm.$resultsState
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncListAndCounts() }
            .store(in: &cancellables)

        vm.$selectedId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncListAndCounts()
            }
            .store(in: &cancellables)

        vm.$filter
            .receive(on: DispatchQueue.main)
            .sink { [weak self] activeFilter in
                self?.syncFilterPills(activeFilter: activeFilter)
            }
            .store(in: &cancellables)

        vm.$query
            .receive(on: DispatchQueue.main)
            .sink { [weak self] query in
                self?.syncSearchField(query: query)
            }
            .store(in: &cancellables)

        vm.$focusSearchTrigger
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.focusSearchField()
                }
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            vm.$previewRow,
            vm.$previewFullImage,
            vm.$previewFullText,
            vm.$previewDevInspect
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] row, image, text, devInspect in
            self?.syncPreviewOverlay(row: row, fullImage: image, fullText: text, devInspect: devInspect)
        }
        .store(in: &cancellables)

        vm.$isEditing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] editing in
                if !editing {
                    self?.hideEditOverlayIfNeeded()
                }
            }
            .store(in: &cancellables)

        vm.$isDiffOpen
            .receive(on: DispatchQueue.main)
            .sink { [weak self] open in
                if !open {
                    self?.hideDiffOverlayIfNeeded()
                }
            }
            .store(in: &cancellables)

        locale.$resolvedLocale
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshLocalizedStrings()
                self?.syncAll()
            }
            .store(in: &cancellables)

        vm.onColdStartLoaded = { [weak self] in
            DispatchQueue.main.async {
                self?.listView.animateColdStagger()
            }
        }
        vm.onNewItemsArrived = { [weak self] newIds in
            DispatchQueue.main.async {
                self?.listView.animateArrival(ids: newIds)
            }
        }
        vm.onAnimateDelete = { [weak self] itemId, commit in
            guard let self else { commit(); return }
            self.listView.animateDelete(itemId: itemId, completion: commit)
        }
        vm.onAnimatePaste = { [weak self] itemId, commit in
            guard let self else { commit(); return }
            self.listView.animatePasteFlash(itemId: itemId, completion: commit)
        }
        vm.onFeedback = { [weak self] event in
            self?.handleFeedback(event)
        }
        vm.onRequestEdit = { [weak self] row in
            DispatchQueue.main.async {
                self?.beginEdit(row: row)
            }
        }
        vm.onCancelEdit = { [weak self] in
            self?.cancelEdit()
        }
        vm.onRequestDiff = { [weak self] anchor in
            self?.beginDiff(anchor: anchor)
        }
        vm.onCancelDiff = { [weak self] in
            self?.cancelDiff()
        }
    }

    private func handleFeedback(_ event: ClipboardFeedbackEvent) {
        switch event {
        case .pinned(let id, let nowPinned):
            DispatchQueue.main.async { [weak self] in
                self?.listView.animatePinPop(itemId: id)
            }
            hudToast.show(
                text: locale.str(nowPinned ? L10n.Clipboard.pinned : L10n.Clipboard.unpinned),
                symbol: nowPinned ? PinClipIcons.pinFilled : PinClipIcons.pin,
                tint: nowPinned ? DesignTokens.Theme.Status.warning.dynamic : DesignTokens.Theme.Text.secondary.dynamic
            )
        case .deleted:
            hudToast.show(
                text: locale.str(L10n.Clipboard.deleted),
                symbol: PinClipIcons.trash,
                tint: DesignTokens.Theme.Status.danger.dynamic
            )
        case .cleared:
            hudToast.show(
                text: locale.str(L10n.Settings.statusClipboardCleared),
                symbol: "checkmark.circle.fill",
                tint: DesignTokens.Theme.Status.success.dynamic
            )
        case .stackAdded:
            PinMotion.haptic(.alignment)
            hudToast.show(
                text: locale.str(L10n.Stack.addedToast),
                symbol: PinClipIcons.pasteStack,
                tint: DesignTokens.Theme.Accent.fg.dynamic
            )
        case .snippetSaved:
            PinMotion.haptic(.alignment)
            hudToast.show(
                text: locale.str(L10n.Clipboard.snippetSaved),
                symbol: "checkmark.circle.fill",
                tint: DesignTokens.Theme.Status.success.dynamic
            )
        case .snippetSaveFailed(let msg):
            hudToast.show(
                text: msg,
                symbol: "exclamationmark.triangle.fill",
                tint: DesignTokens.Theme.Status.danger.dynamic
            )
        case .devCopied:
            hudToast.show(
                text: locale.str(L10n.Dev.transformedCopied),
                symbol: "checkmark.circle.fill",
                tint: DesignTokens.Theme.Status.success.dynamic
            )
        case .diffCopied:
            PinMotion.haptic(.levelChange)
            hudToast.show(
                text: locale.str(L10n.Dev.diffCopied),
                symbol: "checkmark.circle.fill",
                tint: DesignTokens.Theme.Status.success.dynamic
            )
        case .diffNeedTwo:
            hudToast.show(
                text: locale.str(L10n.Dev.diffNeedTwo),
                symbol: "info.circle.fill",
                tint: DesignTokens.Theme.Text.secondary.dynamic
            )
        case .qrFailed, .diffFailed, .diffCopyFailed, .textUnavailable, .filePasteFailed:
            let message: L10nText
            switch event {
            case .qrFailed(let tooLong): message = tooLong ? L10n.Dev.qrTooLong : L10n.Dev.qrFailed
            case .diffFailed(let limit): message = limit ? L10n.Dev.diffLimit : L10n.Dev.diffFailed
            case .diffCopyFailed: message = L10n.Pin.toastCopyFailed
            case .filePasteFailed(let failure): message = failure.message
            default: message = L10n.Dev.textUnavailable
            }
            hudToast.show(
                text: locale.str(message),
                symbol: "exclamationmark.triangle.fill",
                tint: DesignTokens.Theme.Status.danger.dynamic
            )
        }
    }

    private func syncAll() {
        guard let vm else { return }
        syncSearchField(query: vm.query)
        syncFilterPills(activeFilter: vm.filter)
        syncListAndCounts()
        syncPreviewOverlay(
            row: vm.previewRow,
            fullImage: vm.previewFullImage,
            fullText: vm.previewFullText,
            devInspect: vm.previewDevInspect
        )
    }

    private func syncSearchField(query: String) {
        if searchField.stringValue != query {
            isUpdatingSearchFieldProgrammatically = true
            searchField.stringValue = query
            isUpdatingSearchFieldProgrammatically = false
        }
        let hasQuery = !query.isEmpty
        clearQueryButton.isHidden = !hasQuery
        escHintPill.isHidden = hasQuery
    }

    private func syncFilterPills(activeFilter: String) {
        currentFilter = activeFilter
        for (tag, btn) in filterButtons {
            btn.setActive(tag == activeFilter)
        }
        updateFilterIndicator(animated: true)
    }

    private func updateFilterIndicator(animated: Bool) {
        guard let btn = filterButtons[currentFilter], btn.window != nil else {
            filterIndicator.setVisible(false)
            return
        }
        let target = btn.convert(btn.bounds, to: filterPillGroup)
        guard target.width > 0, target.height > 0 else { return }

        if !animated,
           abs(target.minX - lastFilterIndicatorTarget.minX) < 0.5,
           abs(target.minY - lastFilterIndicatorTarget.minY) < 0.5,
           abs(target.width - lastFilterIndicatorTarget.width) < 0.5,
           abs(target.height - lastFilterIndicatorTarget.height) < 0.5 {
            return
        }
        lastFilterIndicatorTarget = target
        filterIndicator.setFrame(target, animated: animated)
    }

    override func layout() {
        super.layout()
        updateFilterIndicator(animated: false)
    }

    private func syncListAndCounts() {
        guard let vm else { return }
        let rows = vm.rows
        let ready = vm.resultsState == .ready
        countPill.setCount(ready ? rows.count : 0)
        let isEmpty = rows.isEmpty || !ready
        if isEmpty {
            updateEmptyStateCopy()
        }
        emptyStateView.setVisible(isEmpty)
        listView.isHidden = isEmpty
        listView.sync(
            rows: rows,
            selectedId: vm.selectedId,
            isChinese: locale.isChinese,
            actions: makeTableActions()
        )
    }

    private func updateEmptyStateCopy() {
        guard let vm else { return }
        let isSearchingOrFiltering = !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || vm.filter != "all"
        switch vm.resultsState {
        case .loading:
            emptyStateView.configure(symbol: PinClipIcons.search, title: locale.str(L10n.Clipboard.loading), subtitle: "")
            emptyStateView.setAction(title: nil)
        case .failed:
            emptyStateView.configure(
                symbol: PinClipIcons.search,
                title: locale.str(L10n.Clipboard.loadFailed),
                subtitle: locale.str(L10n.Clipboard.loadFailedHint)
            )
            emptyStateView.setAction(title: locale.str(L10n.Clipboard.retry), target: self, action: #selector(retrySearch))
        case .ready where isSearchingOrFiltering:
            emptyStateView.configure(
                symbol: PinClipIcons.search,
                title: locale.str(L10n.Clipboard.noResult),
                subtitle: locale.str(L10n.Clipboard.noResultHint)
            )
            emptyStateView.setAction(title: locale.str(L10n.Clipboard.clearFilters), target: self, action: #selector(clearSearchAndFilters))
        case .ready:
            emptyStateView.configure(
                symbol: PinClipIcons.clipboard,
                title: locale.str(L10n.Clipboard.empty),
                subtitle: locale.str(L10n.Clipboard.emptyHint)
            )
            emptyStateView.setAction(title: nil)
        }
    }

    @objc private func retrySearch() { vm?.retrySearch() }
    @objc private func clearSearchAndFilters() { vm?.clearSearchAndFilters() }

    private func syncPreviewOverlay(
        row: ClipRowPresentation?,
        fullImage: NSImage?,
        fullText: String?,
        devInspect: DevInspectResult?
    ) {
        guard let row else {
            previewOverlay.isHidden = true
            previewOverlay.clear()
            return
        }
        previewOverlay.update(
            row: row,
            fullImage: fullImage,
            fullText: fullText,
            devInspect: devInspect,
            locale: locale
        )
        previewOverlay.isHidden = false
    }

    // MARK: - Edit & Paste Overlay

    private func beginEdit(row: ClipRowPresentation) {
        guard let vm else { return }
        vm.closePreview()
        previewOverlay.isHidden = true
        editingItemId = row.id
        let session = UUID()
        editSession = session
        let allowText = !row.item.isImage && !row.item.isFile
        editOverlay.present(
            text: allowText && !row.item.isContentTruncated ? row.item.content : nil,
            note: row.item.note,
            isCode: row.visualKind == .code,
            allowTextEdit: allowText,
            locale: locale
        )
        editOverlay.isHidden = false
        vm.beginEditing()
        if allowText && row.item.isContentTruncated {
            vm.loadFullContent(id: row.id, fallback: "", isTruncated: true) { [weak self] full in
                guard let self, self.editSession == session, !self.editOverlay.isHidden else { return }
                self.editOverlay.setLoadedText(full, locale: self.locale)
            }
        }
    }

    private func saveSnippetEdit(note: String, content: String?) {
        guard let vm, let itemId = editingItemId else { return }
        guard vm.saveSnippet(id: itemId, note: note, content: content) else { return }
        vm.endEditing()
        hideEditOverlayIfNeeded()
        focusSearchField()
    }

    private func hideEditOverlayIfNeeded() {
        editingItemId = nil
        guard !editOverlay.isHidden else { return }
        editOverlay.isHidden = true
        editOverlay.clear()
    }

    private func cancelEdit() {
        vm?.endEditing()
        hideEditOverlayIfNeeded()
        focusSearchField()
    }

    private func confirmEdit(text: String) {
        guard let vm else { return }
        vm.endEditing()
        hideEditOverlayIfNeeded()
        guard !text.isEmpty else {
            focusSearchField()
            return
        }
        vm.pasteEditedText(text)
    }

    // MARK: - Text Diff Overlay

    private func beginDiff(anchor: ClipRowPresentation?) {
        guard let vm else { return }
        let textRows = vm.rows.filter { !$0.item.isImage }
        guard textRows.count >= 2 else {
            vm.notifyDiffNeedTwo()
            return
        }

        guard let anchor, let anchorIdx = textRows.firstIndex(where: { $0.id == anchor.id }) else {
            handleFeedback(.textUnavailable)
            return
        }
        let leftIdx = (anchorIdx + 1 < textRows.count) ? anchorIdx + 1 : anchorIdx - 1
        let rightIdx = anchorIdx

        let candidates: [ClipboardDiffOverlayView.Candidate] = textRows.enumerated().map { idx, row in
            let compact = row.previewText
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = compact.count > 30 ? String(compact.prefix(30)) + "…" : compact
            return ClipboardDiffOverlayView.Candidate(
                id: row.id,
                label: "#\(idx + 1) · \(clipped)",
                previewContent: row.item.content,
                isTruncated: row.item.isContentTruncated
            )
        }

        vm.closePreview()
        hideEditOverlayIfNeeded()
        diffOverlay.present(candidates: candidates, leftIndex: leftIdx, rightIndex: rightIdx, locale: locale)
        diffOverlay.isHidden = false
        vm.beginDiff()
        diffOverlay.focusDocument()
    }

    private func hideDiffOverlayIfNeeded() {
        guard !diffOverlay.isHidden else { return }
        diffOverlay.isHidden = true
        diffOverlay.clear()
    }

    private func cancelDiff() {
        vm?.endDiff()
        hideDiffOverlayIfNeeded()
        focusSearchField()
    }

    private func refreshLocalizedStrings() {
        searchField.placeholderString = locale.str(L10n.Clipboard.searchField)
        searchField.toolTip = locale.str(L10n.Clipboard.searchPlaceholder)
        searchField.setAccessibilityLabel(locale.str(L10n.Clipboard.searchField))
        clearQueryButton.setAccessibilityLabel(locale.str(L10n.Clipboard.clearSearch))
        filterButtons["all"]?.setTitle(locale.str(L10n.Clipboard.filterAll))
        filterButtons["text"]?.setTitle(
            locale.str(L10n.Clipboard.filterText),
            dotColor: DesignTokens.ContentType.text
        )
        filterButtons["image"]?.setTitle(
            locale.str(L10n.Clipboard.filterImage),
            dotColor: DesignTokens.ContentType.image
        )
        filterButtons["file"]?.setTitle(locale.str(L10n.Clipboard.filterFile))
        filterButtons["pinned"]?.setTitle(locale.str(L10n.Clipboard.filterPinned))
        updateEmptyStateCopy()

        footerPasteHint.setLabel(locale.str(L10n.Clipboard.footerPaste))
        footerQuickHint.setLabel(locale.str(L10n.Clipboard.footerQuick))
        footerLookHint.setLabel(locale.str(L10n.Clipboard.footerLook))
        footerFilterHint.setLabel(locale.str(L10n.Clipboard.footerFilter))

        let clearAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: DesignTokens.Theme.Text.secondary.dynamic
        ]
        clearUnpinnedButton.attributedTitle = NSAttributedString(
            string: locale.str(L10n.Clipboard.clearUnpinned),
            attributes: clearAttrs
        )
        pasteStackButton.title = locale.str(L10n.Stack.panelBtn)
        pasteStackButton.toolTip = locale.str(L10n.Stack.emptyHint)
        clearUnpinnedButton.toolTip = locale.str(L10n.Settings.clipClear)
    }

    private func applyDynamicColors() {
        let isDark = ThemeColor.isDark(effectiveAppearance)

        searchContainer.layer?.backgroundColor = DesignTokens.Theme.Input.rest.cgColor(isDark: isDark)
        searchFocusLine.layer?.backgroundColor = DesignTokens.Theme.Input.focusRing.cgColor(isDark: isDark)
        filterPillGroup.layer?.backgroundColor = DesignTokens.Theme.Control.track.cgColor(isDark: isDark)
        topDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        bottomDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        footerContainer.layer?.backgroundColor = DesignTokens.Theme.Surface.raised.cgColor(isDark: isDark)

        filterIndicator.applyColors(isDark: isDark)
        emptyStateView.refreshAppearance()
        hudToast.refreshAppearance()
        borderOverlayView.refreshAppearance()
        escHintPill.refreshAppearance()
        countPill.refreshAppearance()
        for btn in filterButtons.values {
            btn.refreshAppearance()
        }
        footerPasteHint.refreshAppearance()
        footerQuickHint.refreshAppearance()
        footerLookHint.refreshAppearance()
        footerFilterHint.refreshAppearance()
        previewOverlay.refreshAppearance()
        editOverlay.refreshAppearance()
        diffOverlay.refreshAppearance()
    }

    // MARK: - Actions & NSTextFieldDelegate

    @objc private func handleClearQuery() {
        vm?.query = ""
        focusSearchField()
    }

    @objc private func handleFilterTap(_ sender: FilterPillButton) {
        vm?.filter = sender.filterTag
    }

    @objc private func handleStartPasteStack() {
        vm?.startPasteStack()
    }

    @objc private func handleClearUnpinned() {
        vm?.clearUnpinned()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        setSearchFocusRing(active: true)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        setSearchFocusRing(active: false)
    }

    private func setSearchFocusRing(active: Bool) {
        let target: CGFloat = active ? 1.0 : 0.0
        if PinMotion.allowsFade {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = DesignTokens.Motion.Duration.fast
                searchFocusLine.animator().alphaValue = target
            }
        } else {
            searchFocusLine.alphaValue = target
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !isUpdatingSearchFieldProgrammatically else { return }
        vm?.query = searchField.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if vm?.isDiffOpen == true { return true }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            vm?.pasteSelected()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            vm?.handleEscape()
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            vm?.moveSelection(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            vm?.moveSelection(delta: -1)
            return true
        }
        return false
    }
}

// MARK: - Pure AppKit Micro UI Primitives

private final class PassThroughBorderView: NSView {
    private let topHighlightLayer = CALayer()

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.window
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.addSublayer(topHighlightLayer)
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
        let inset = DesignTokens.Radius.window * 0.7
        topHighlightLayer.frame = CGRect(
            x: inset,
            y: max(0, bounds.height - 1.5),
            width: max(0, bounds.width - inset * 2),
            height: 1
        )
        CATransaction.commit()
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        topHighlightLayer.backgroundColor = DesignTokens.Theme.Border.highlight.cgColor(isDark: isDark)
    }
}

private final class FilterPillButton: NSButton {
    let filterTag: String
    private var active = false
    private var titleText = ""
    private var dotColor: NSColor?
    private var dotImageCache: NSImage?

    init(filterTag: String) {
        self.filterTag = filterTag
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 20, height: 22)
    }

    func setTitle(_ text: String, dotColor: NSColor? = nil) {
        titleText = text
        self.dotColor = dotColor
        dotImageCache = nil
        refreshAppearance()
        invalidateIntrinsicContentSize()
    }

    func setActive(_ isActive: Bool) {
        active = isActive
        refreshAppearance()
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        let font = DesignTokens.TypeScale.caption.font
        let color = active
            ? DesignTokens.Theme.Text.onAccent.resolved(isDark: isDark)
            : DesignTokens.Theme.Text.secondary.resolved(isDark: isDark)

        let title = NSMutableAttributedString()
        if let dotColor {
            let attachment = NSTextAttachment()
            attachment.image = makeDotImage(color: dotColor)
            attachment.bounds = NSRect(x: 0, y: 1.5, width: 6, height: 6)
            title.append(NSAttributedString(attachment: attachment))
            title.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        title.append(
            NSAttributedString(
                string: titleText,
                attributes: [.font: font, .foregroundColor: color]
            )
        )
        attributedTitle = title
        // The active fill belongs to AuroraIndicatorLayer, not to the button.
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    private func makeDotImage(color: NSColor) -> NSImage {
        if let dotImageCache { return dotImageCache }
        let size = NSSize(width: 6, height: 6)
        let image = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        dotImageCache = image
        return image
    }
}

private final class KeycapPillView: NSView {
    private let label = NSTextField(labelWithString: "")

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous

        label.stringValue = text
        label.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        label.textColor = DesignTokens.Theme.Text.secondary.dynamic
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5)
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func refreshAppearance() {
        layer?.backgroundColor = DesignTokens.Theme.Control.keycap
            .cgColor(isDark: ThemeColor.isDark(effectiveAppearance))
    }
}

private final class CountBadgeView: NSView {
    private let label = NSTextField(labelWithString: "0")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        label.textColor = DesignTokens.Theme.Text.secondary.dynamic
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7)
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func setCount(_ count: Int) {
        label.stringValue = "\(count)"
    }

    func refreshAppearance() {
        layer?.backgroundColor = DesignTokens.Theme.Control.keycap
            .cgColor(isDark: ThemeColor.isDark(effectiveAppearance))
    }
}

private final class FooterHintView: NSView {
    private let pill: KeycapPillView
    private let textLabel = NSTextField(labelWithString: "")

    init(key: String) {
        self.pill = KeycapPillView(text: key)
        super.init(frame: .zero)
        pill.translatesAutoresizingMaskIntoConstraints = false

        textLabel.font = .systemFont(ofSize: 10.5)
        textLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        textLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(pill)
        addSubview(textLabel)

        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: leadingAnchor),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            textLabel.leadingAnchor.constraint(equalTo: pill.trailingAnchor, constant: 4),
            textLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func setLabel(_ text: String) {
        textLabel.stringValue = text
    }

    func refreshAppearance() {
        pill.refreshAppearance()
    }
}

// MARK: - Pure AppKit Quick Look Preview Overlay

private final class QuickPreviewOverlayView: NSView {
    var onClose: (() -> Void)?
    var onTranslate: ((ClipItem) -> Void)?
    var onAnnotateImage: ((ClipItem) -> Void)?
    var onPaste: ((ClipItem) -> Void)?
    var onPasteText: ((String) -> Void)?
    var onCopyText: ((String) -> Void)?
    var onPinText: ((String, Bool) -> Void)?
    var onPinQr: ((String, Int64) -> Void)?
    var onDiff: ((ClipRowPresentation) -> Void)?

    private var currentRow: ClipRowPresentation?
    private var originalFullText: String = ""
    private var currentDevInspect: DevInspectResult?
    private var activeTransformId: String?
    private var currentLocale: ThemeLocaleService?
    private var lastIsChinese: Bool?

    private let scrimView = NSView()
    private let cardBackdrop = NSVisualEffectView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let diffButton = NSButton()
    private let qrPinButton = NSButton()
    private let timeLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let headerDivider = NSView()
    private let footerDivider = NSView()

    private let bodyHost = NSView()
    private let imageView = NonExpandingImageView()
    private let spinner = NSProgressIndicator()
    private let textColumnStack = NSStackView()
    private let insightStack = NSStackView()
    private let textScrollView = NSScrollView()
    private let textView = NSTextView()
    private let transformScrollView = NSScrollView()
    private let transformBarStack = NSStackView()
    private var transformButtons: [(id: String?, button: NSButton)] = []

    private let metaLabel = NSTextField(labelWithString: "")
    private let footerButtonsStack = NSStackView()
    private let annotateImageButton = NSButton()
    private let pinTextButton = NSButton()
    private let copyTextButton = NSButton()
    private let translateButton = NSButton()
    private let pasteButton = NSButton()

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

        diffButton.bezelStyle = .rounded
        diffButton.controlSize = .mini
        diffButton.target = self
        diffButton.action = #selector(handleDiffTap)
        diffButton.translatesAutoresizingMaskIntoConstraints = false

        qrPinButton.isBordered = false
        qrPinButton.bezelStyle = .regularSquare
        qrPinButton.image = NSImage(systemSymbolName: PinClipIcons.qrCode, accessibilityDescription: nil)
        qrPinButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        qrPinButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: DesignTokens.TypeScale.body.size, weight: .medium)
        qrPinButton.target = self
        qrPinButton.action = #selector(handleQrPinTap)
        qrPinButton.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.font = .systemFont(ofSize: 11)
        timeLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        closeButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        closeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        closeButton.target = self
        closeButton.action = #selector(handleCloseTap)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(titleLabel)
        header.addSubview(diffButton)
        header.addSubview(qrPinButton)
        header.addSubview(timeLabel)
        header.addSubview(closeButton)
        cardBackdrop.addSubview(header)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(headerDivider)

        bodyHost.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(bodyHost)

        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageView.animates = false
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = DesignTokens.Radius.control
        imageView.layer?.cornerCurve = .continuous
        imageView.layer?.masksToBounds = true
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        bodyHost.addSubview(imageView)

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        bodyHost.addSubview(spinner)

        // Text column stack: [Insights] + [Main text scroll] + [Dev Transform Bar]
        textColumnStack.orientation = .vertical
        textColumnStack.alignment = .leading
        textColumnStack.spacing = 0
        textColumnStack.translatesAutoresizingMaskIntoConstraints = false
        bodyHost.addSubview(textColumnStack)

        insightStack.orientation = .vertical
        insightStack.alignment = .leading
        insightStack.spacing = 6
        insightStack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 6, right: 10)
        insightStack.isHidden = true
        insightStack.translatesAutoresizingMaskIntoConstraints = false

        textScrollView.drawsBackground = false
        textScrollView.hasVerticalScroller = true
        textScrollView.autohidesScrollers = true
        textScrollView.borderType = .noBorder
        textScrollView.translatesAutoresizingMaskIntoConstraints = false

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
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textScrollView.documentView = textView

        transformBarStack.orientation = .horizontal
        transformBarStack.alignment = .centerY
        transformBarStack.spacing = 6
        transformBarStack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        transformBarStack.translatesAutoresizingMaskIntoConstraints = true

        transformScrollView.drawsBackground = false
        transformScrollView.hasHorizontalScroller = false
        transformScrollView.hasVerticalScroller = false
        transformScrollView.borderType = .noBorder
        transformScrollView.documentView = transformBarStack
        transformScrollView.isHidden = true
        transformScrollView.translatesAutoresizingMaskIntoConstraints = false

        textColumnStack.addArrangedSubview(insightStack)
        textColumnStack.addArrangedSubview(textScrollView)
        textColumnStack.addArrangedSubview(transformScrollView)

        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(footerDivider)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        metaLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        annotateImageButton.bezelStyle = .rounded
        annotateImageButton.controlSize = .small
        annotateImageButton.target = self
        annotateImageButton.action = #selector(handleAnnotateImageTap)
        annotateImageButton.translatesAutoresizingMaskIntoConstraints = false

        pinTextButton.bezelStyle = .rounded
        pinTextButton.controlSize = .small
        pinTextButton.target = self
        pinTextButton.action = #selector(handlePinTextTap)
        pinTextButton.translatesAutoresizingMaskIntoConstraints = false

        copyTextButton.bezelStyle = .rounded
        copyTextButton.controlSize = .small
        copyTextButton.target = self
        copyTextButton.action = #selector(handleCopyTextTap)
        copyTextButton.translatesAutoresizingMaskIntoConstraints = false

        translateButton.bezelStyle = .rounded
        translateButton.controlSize = .small
        translateButton.target = self
        translateButton.action = #selector(handleTranslateTap)
        translateButton.translatesAutoresizingMaskIntoConstraints = false

        pasteButton.bezelStyle = .rounded
        pasteButton.controlSize = .small
        pasteButton.bezelColor = DesignTokens.Theme.Accent.fill.dynamic
        pasteButton.target = self
        pasteButton.action = #selector(handlePasteTap)
        pasteButton.translatesAutoresizingMaskIntoConstraints = false

        footerButtonsStack.orientation = .horizontal
        footerButtonsStack.alignment = .centerY
        footerButtonsStack.spacing = 6
        footerButtonsStack.detachesHiddenViews = true
        footerButtonsStack.translatesAutoresizingMaskIntoConstraints = false
        for btn in [annotateImageButton, pinTextButton, translateButton, copyTextButton, pasteButton] {
            footerButtonsStack.addArrangedSubview(btn)
        }

        footer.addSubview(metaLabel)
        footer.addSubview(footerButtonsStack)
        cardBackdrop.addSubview(footer)

        NSLayoutConstraint.activate([
            scrimView.topAnchor.constraint(equalTo: topAnchor),
            scrimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrimView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrimView.bottomAnchor.constraint(equalTo: bottomAnchor),

            cardBackdrop.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            cardBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            cardBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            cardBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),

            header.topAnchor.constraint(equalTo: cardBackdrop.topAnchor),
            header.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),

            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),
            timeLabel.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -8),
            timeLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            qrPinButton.trailingAnchor.constraint(equalTo: timeLabel.leadingAnchor, constant: -DesignTokens.Space.s2),
            qrPinButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            qrPinButton.widthAnchor.constraint(equalToConstant: DesignTokens.Space.s5),
            qrPinButton.heightAnchor.constraint(equalToConstant: DesignTokens.Space.s5),
            diffButton.trailingAnchor.constraint(equalTo: qrPinButton.leadingAnchor, constant: -DesignTokens.Space.s2),
            diffButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            headerDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            bodyHost.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            bodyHost.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            bodyHost.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            bodyHost.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            imageView.topAnchor.constraint(equalTo: bodyHost.topAnchor, constant: 12),
            imageView.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor, constant: 12),
            imageView.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor, constant: -12),
            imageView.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor, constant: -12),

            spinner.centerXAnchor.constraint(equalTo: bodyHost.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: bodyHost.centerYAnchor),

            textColumnStack.topAnchor.constraint(equalTo: bodyHost.topAnchor),
            textColumnStack.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            textColumnStack.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            textColumnStack.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor),

            insightStack.widthAnchor.constraint(equalTo: textColumnStack.widthAnchor),
            textScrollView.widthAnchor.constraint(equalTo: textColumnStack.widthAnchor),
            transformScrollView.widthAnchor.constraint(equalTo: textColumnStack.widthAnchor),
            transformScrollView.heightAnchor.constraint(equalToConstant: 34),

            footerDivider.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footer.leadingAnchor.constraint(equalTo: cardBackdrop.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: cardBackdrop.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: cardBackdrop.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 40),

            metaLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            metaLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerButtonsStack.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            footerButtonsStack.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
    }

    func update(
        row: ClipRowPresentation,
        fullImage: NSImage?,
        fullText: String?,
        devInspect: DevInspectResult?,
        locale: ThemeLocaleService
    ) {
        let rowChanged = currentRow?.id != row.id
        currentRow = row
        currentLocale = locale
        if rowChanged {
            activeTransformId = nil
        }

        titleLabel.stringValue = locale.str(L10n.Clipboard.previewTitle)
        diffButton.title = locale.str(L10n.Dev.diffAction)
        diffButton.toolTip = locale.str(L10n.Dev.diffTooltipMac)
        qrPinButton.toolTip = locale.str(L10n.Dev.qrPinTooltip)
        timeLabel.stringValue = locale.isChinese ? row.relativeTimeZh : row.relativeTimeEn
        annotateImageButton.title = locale.str(L10n.Clipboard.annotateImage)
        pinTextButton.title = locale.str(L10n.Clipboard.pinText)
        copyTextButton.title = locale.str(L10n.Common.copy)
        translateButton.title = locale.str(L10n.Translate.action)
        pasteButton.title = locale.str(L10n.Clipboard.pasteEnter)

        if row.item.isImage {
            let hasImagePath = !(row.item.image_path?.isEmpty ?? true)
            textColumnStack.isHidden = true
            diffButton.isHidden = true
            qrPinButton.isHidden = true
            annotateImageButton.isHidden = !hasImagePath
            pinTextButton.isHidden = true
            copyTextButton.isHidden = true
            translateButton.isHidden = !hasImagePath
            currentDevInspect = nil
            if let img = fullImage {
                spinner.stopAnimation(nil)
                imageView.image = img
                imageView.isHidden = false
            } else {
                imageView.image = nil
                imageView.isHidden = true
                spinner.startAnimation(nil)
            }
            if let w = row.item.image_width, let h = row.item.image_height {
                metaLabel.stringValue = "\(w) × \(h) px"
            } else {
                metaLabel.stringValue = ""
            }
        } else {
            let isFile = row.item.isFile
            spinner.stopAnimation(nil)
            imageView.image = nil
            imageView.isHidden = true
            textColumnStack.isHidden = false
            annotateImageButton.isHidden = true
            diffButton.isHidden = isFile
            qrPinButton.isHidden = isFile
            qrPinButton.isEnabled = !isFile && fullText != nil
            pinTextButton.isHidden = isFile
            copyTextButton.isHidden = isFile
            translateButton.isHidden = isFile

            originalFullText = fullText ?? row.item.content
            let localeChanged = lastIsChinese != locale.isChinese
            lastIsChinese = locale.isChinese
            if currentDevInspect != devInspect || rowChanged || localeChanged {
                currentDevInspect = devInspect
                if let activeId = activeTransformId,
                   devInspect?.transforms.contains(where: { $0.id == activeId }) != true {
                    activeTransformId = nil
                }
                rebuildDevInsights(devInspect?.insights ?? [], locale: locale)
                rebuildDevTransformBar(devInspect?.transforms ?? [], locale: locale)
            }
            applyDisplayedText(row: row, locale: locale)
        }
    }

    private func activeDisplayText() -> String {
        if let activeId = activeTransformId,
           let tf = currentDevInspect?.transforms.first(where: { $0.id == activeId }) {
            return tf.output
        }
        return originalFullText
    }

    private func applyDisplayedText(row: ClipRowPresentation, locale: ThemeLocaleService) {
        let displayText = activeDisplayText()
        let useMono = activeTransformId != nil || row.visualKind == .code
        textView.font = useMono
            ? DesignTokens.TypeScale.mono.font
            : .systemFont(ofSize: 13)
        if textView.string != displayText {
            textView.string = displayText
            textView.scrollToBeginningOfDocument(nil)
        }
        let count = activeTransformId == nil ? row.charCount : displayText.count
        metaLabel.stringValue = "\(count) \(locale.str(L10n.Clipboard.unitChars))"
        refreshTransformButtonStyles()
    }

    private func rebuildDevInsights(_ insights: [DevInsight], locale: ThemeLocaleService) {
        for sub in insightStack.arrangedSubviews {
            insightStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        guard !insights.isEmpty else {
            insightStack.isHidden = true
            return
        }
        let isDark = ThemeColor.isDark(effectiveAppearance)
        for insight in insights.prefix(2) {
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.cornerRadius = DesignTokens.Radius.control
            pill.layer?.cornerCurve = .continuous
            pill.layer?.borderWidth = 0.75
            pill.layer?.backgroundColor = DesignTokens.Theme.Card.rest.cgColor(isDark: isDark)
            pill.layer?.borderColor = DesignTokens.Theme.Border.hairline.cgColor(isDark: isDark)
            pill.translatesAutoresizingMaskIntoConstraints = false

            let badge = NSTextField(labelWithString: Self.insightLabel(for: insight, locale: locale))
            badge.font = .systemFont(ofSize: 10.5, weight: .semibold)
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 4
            badge.layer?.masksToBounds = true
            badge.translatesAutoresizingMaskIntoConstraints = false

            let badgeBg: CGColor
            if insight.status == "expired" {
                badge.textColor = DesignTokens.Theme.Status.danger.dynamic
                badgeBg = DesignTokens.Theme.Status.dangerSoft.cgColor(isDark: isDark)
            } else if insight.status == "valid" {
                badge.textColor = DesignTokens.Theme.Status.success.dynamic
                badgeBg = DesignTokens.Theme.Status.successSoft.cgColor(isDark: isDark)
            } else {
                badge.textColor = DesignTokens.Theme.Accent.fg.dynamic
                badgeBg = DesignTokens.Theme.Accent.soft.cgColor(isDark: isDark)
            }
            badge.layer?.backgroundColor = badgeBg

            let valueField = NSTextField(labelWithString: insight.value)
            valueField.font = DesignTokens.TypeScale.mono.font
            valueField.textColor = DesignTokens.Theme.Text.primary.dynamic
            valueField.isSelectable = true
            valueField.lineBreakMode = .byTruncatingTail
            valueField.translatesAutoresizingMaskIntoConstraints = false

            pill.addSubview(badge)
            pill.addSubview(valueField)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                badge.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                valueField.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8),
                valueField.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                valueField.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                pill.heightAnchor.constraint(equalToConstant: 26)
            ])
            insightStack.addArrangedSubview(pill)
            pill.widthAnchor.constraint(equalTo: insightStack.widthAnchor, constant: -20).isActive = true
        }
        insightStack.isHidden = false
    }

    private func rebuildDevTransformBar(_ transforms: [DevTransform], locale: ThemeLocaleService) {
        for sub in transformBarStack.arrangedSubviews {
            transformBarStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        transformButtons.removeAll()
        guard !transforms.isEmpty else {
            transformScrollView.isHidden = true
            return
        }

        let origBtn = makeTransformButton(title: locale.str(L10n.Dev.tfOriginal), tag: -1)
        transformBarStack.addArrangedSubview(origBtn)
        transformButtons.append((nil, origBtn))

        for (idx, tf) in transforms.enumerated() {
            let btn = makeTransformButton(title: Self.transformLabel(for: tf.id, locale: locale), tag: idx)
            transformBarStack.addArrangedSubview(btn)
            transformButtons.append((tf.id, btn))
        }
        transformBarStack.layoutSubtreeIfNeeded()
        let fitting = transformBarStack.fittingSize
        let minWidth = max(transformScrollView.bounds.width, 200)
        transformBarStack.frame = NSRect(x: 0, y: 0, width: max(fitting.width, minWidth), height: 34)
        transformScrollView.contentView.scroll(to: .zero)
        transformScrollView.reflectScrolledClipView(transformScrollView.contentView)
        transformScrollView.isHidden = false
        refreshTransformButtonStyles()
    }

    private func makeTransformButton(title: String, tag: Int) -> NSButton {
        let btn = NSButton()
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = DesignTokens.Radius.control - 2
        btn.layer?.cornerCurve = .continuous
        btn.layer?.borderWidth = 0.75
        btn.tag = tag
        btn.target = self
        btn.action = #selector(handleTransformTap(_:))
        btn.title = "  \(title)  "
        btn.font = .systemFont(ofSize: 11, weight: .medium)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return btn
    }

    private func refreshTransformButtonStyles() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        for entry in transformButtons {
            let selected = entry.id == activeTransformId
            entry.button.contentTintColor = selected
                ? DesignTokens.Theme.Accent.fg.dynamic
                : DesignTokens.Theme.Text.secondary.dynamic
            entry.button.layer?.backgroundColor = selected
                ? DesignTokens.Theme.Accent.soft.cgColor(isDark: isDark)
                : DesignTokens.Theme.Control.track.cgColor(isDark: isDark)
            entry.button.layer?.borderColor = selected
                ? DesignTokens.Theme.Accent.fg.cgColor(isDark: isDark)
                : DesignTokens.Theme.Border.hairline.cgColor(isDark: isDark)
        }
    }

    private static func insightLabel(for insight: DevInsight, locale: ThemeLocaleService) -> String {
        switch insight.label_key {
        case "jwt":
            let base = locale.str(L10n.Dev.insightJwt)
            if insight.status == "expired" {
                return " \(base) · \(locale.str(L10n.Dev.insightJwtExpired)) "
            } else if insight.status == "valid" {
                return " \(base) · \(locale.str(L10n.Dev.insightJwtValid)) "
            }
            return " \(base) "
        case "timestamp": return " \(locale.str(L10n.Dev.insightTimestamp)) "
        case "datetime": return " \(locale.str(L10n.Dev.insightDatetime)) "
        case "json_escaped": return " \(locale.str(L10n.Dev.insightJsonEscaped)) "
        case "url_query": return " \(locale.str(L10n.Dev.insightUrlQuery)) "
        case "url_decoded": return " \(locale.str(L10n.Dev.insightUrlDecoded)) "
        case "base64": return " \(locale.str(L10n.Dev.insightBase64)) "
        case "curl": return " \(locale.str(L10n.Dev.insightCurl)) "
        case "cron": return " \(locale.str(L10n.Dev.insightCron)) "
        default: return " \(insight.label_key) "
        }
    }

    private static func transformLabel(for id: String, locale: ThemeLocaleService) -> String {
        switch id {
        case "jwt_decode": return locale.str(L10n.Dev.tfJwtDecode)
        case "curl_summary": return locale.str(L10n.Dev.tfCurlSummary)
        case "curl_redact": return locale.str(L10n.Dev.tfCurlRedact)
        case "cron_schedule": return locale.str(L10n.Dev.tfCronSchedule)
        case "timestamp_local": return locale.str(L10n.Dev.tfTimestampLocal)
        case "timestamp_utc": return locale.str(L10n.Dev.tfTimestampUtc)
        case "datetime_unix_s": return locale.str(L10n.Dev.tfDatetimeUnixS)
        case "datetime_unix_ms": return locale.str(L10n.Dev.tfDatetimeUnixMs)
        case "json_pretty": return locale.str(L10n.Dev.tfJsonPretty)
        case "json_minify": return locale.str(L10n.Dev.tfJsonMinify)
        case "json_unescape": return locale.str(L10n.Dev.tfJsonUnescape)
        case "url_decode": return locale.str(L10n.Dev.tfUrlDecode)
        case "url_encode": return locale.str(L10n.Dev.tfUrlEncode)
        case "url_query_json": return locale.str(L10n.Dev.tfUrlQueryJson)
        case "base64_decode": return locale.str(L10n.Dev.tfBase64Decode)
        case "base64_encode": return locale.str(L10n.Dev.tfBase64Encode)
        case "redact_secrets": return locale.str(L10n.Dev.tfRedactSecrets)
        case "single_line": return locale.str(L10n.Dev.tfSingleLine)
        case "case_camel": return locale.str(L10n.Dev.tfCaseCamel)
        case "case_snake": return locale.str(L10n.Dev.tfCaseSnake)
        case "case_pascal": return locale.str(L10n.Dev.tfCasePascal)
        case "case_kebab": return locale.str(L10n.Dev.tfCaseKebab)
        case "case_upper_snake": return locale.str(L10n.Dev.tfCaseUpperSnake)
        default: return id
        }
    }

    func clear() {
        currentRow = nil
        originalFullText = ""
        currentDevInspect = nil
        activeTransformId = nil
        spinner.stopAnimation(nil)
        imageView.image = nil
        textView.string = ""
        insightStack.isHidden = true
        transformScrollView.isHidden = true
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        // Dim overlay: intentionally a fixed black alpha in both appearances (no palette token).
        scrimView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        cardBackdrop.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        headerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        footerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        if let locale = currentLocale, let insights = currentDevInspect?.insights {
            rebuildDevInsights(insights, locale: locale)
        }
        refreshTransformButtonStyles()
    }

    @objc private func handleTransformTap(_ sender: NSButton) {
        if sender.tag < 0 {
            activeTransformId = nil
        } else if let transforms = currentDevInspect?.transforms, sender.tag < transforms.count {
            let tappedId = transforms[sender.tag].id
            activeTransformId = (activeTransformId == tappedId) ? nil : tappedId
        }
        if let row = currentRow, let locale = currentLocale {
            applyDisplayedText(row: row, locale: locale)
        }
    }

    @objc private func handleScrimClick() {
        onClose?()
    }

    @objc private func handleCloseTap() {
        onClose?()
    }

    @objc private func handlePinTextTap() {
        let text = activeDisplayText()
        guard !text.isEmpty else { return }
        let useMono = activeTransformId != nil || currentRow?.visualKind == .code
        onPinText?(text, useMono)
    }

    @objc private func handleQrPinTap() {
        let text = activeDisplayText()
        guard !text.isEmpty else { return }
        guard qrPinButton.isEnabled, let row = currentRow else { return }
        onPinQr?(text, row.id)
    }

    @objc private func handleDiffTap() {
        if let row = currentRow {
            onDiff?(row)
        }
    }

    @objc private func handleCopyTextTap() {
        let text = activeDisplayText()
        guard !text.isEmpty else { return }
        onCopyText?(text)
    }

    @objc private func handleTranslateTap() {
        if let item = currentRow?.item {
            onTranslate?(item)
        }
    }

    @objc private func handleAnnotateImageTap() {
        if let item = currentRow?.item {
            onAnnotateImage?(item)
        }
    }

    @objc private func handlePasteTap() {
        if activeTransformId != nil {
            let text = activeDisplayText()
            if !text.isEmpty {
                onPasteText?(text)
            }
        } else if let item = currentRow?.item {
            onPaste?(item)
        }
    }
}

/// `NSImageView` whose intrinsic size never pushes AutoLayout to resize its hosting panel
/// when displaying high-resolution screenshots in Quick Preview.
private final class NonExpandingImageView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}
