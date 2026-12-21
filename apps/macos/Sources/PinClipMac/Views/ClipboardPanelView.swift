import AppKit
import Combine

/// 100% pure AppKit Clipboard popup panel view (zero SwiftUI / AttributeGraph / Metal overhead).
/// Keeps daily Clipboard + Screenshot usage completely free of SwiftUI framework residency while
/// matching the visual polish, keyboard navigation, and Quick Look preview of the panel.
final class ClipboardPanelNSView: NSView, NSTextFieldDelegate {
    private static let filterTags = ["all", "text", "image", "pinned"]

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
    private let footerFilterHint = FooterHintView(key: "Tab")
    private let clearUnpinnedButton = NSButton()

    private let previewOverlay = QuickPreviewOverlayView()
    private let editOverlay = ClipboardEditOverlayView()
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
        window?.makeFirstResponder(searchField)
    }

    func teardown() {
        cancellables.removeAll()
        vm?.onColdStartLoaded = nil
        vm?.onNewItemsArrived = nil
        vm?.onAnimateDelete = nil
        vm?.onAnimatePaste = nil
        vm?.onFeedback = nil
        vm?.onRequestEdit = nil
        vm?.onCancelEdit = nil
        searchField.delegate = nil
        listView?.teardown()
        hudToast.dismiss()
        previewOverlay.clear()
        editOverlay.clear()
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

        for tag in Self.filterTags {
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
        contentHost.addSubview(hudToast)

        NSLayoutConstraint.activate([
            listView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            listView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            listView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            listView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

            emptyStateView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

            hudToast.centerXAnchor.constraint(equalTo: contentHost.centerXAnchor),
            hudToast.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -10)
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

        clearUnpinnedButton.isBordered = false
        clearUnpinnedButton.bezelStyle = .regularSquare
        clearUnpinnedButton.font = .systemFont(ofSize: 11)
        clearUnpinnedButton.contentTintColor = DesignTokens.Theme.Text.secondary.dynamic
        clearUnpinnedButton.target = self
        clearUnpinnedButton.action = #selector(handleClearUnpinned)
        clearUnpinnedButton.translatesAutoresizingMaskIntoConstraints = false

        footerContainer.addSubview(hintsStack)
        footerContainer.addSubview(clearUnpinnedButton)
        addSubview(footerContainer)

        NSLayoutConstraint.activate([
            hintsStack.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 12),
            hintsStack.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            clearUnpinnedButton.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -12),
            clearUnpinnedButton.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            hintsStack.trailingAnchor.constraint(lessThanOrEqualTo: clearUnpinnedButton.leadingAnchor, constant: -8)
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
        previewOverlay.onPaste = { [weak self] item in
            self?.vm?.paste(item: item)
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
        addSubview(editOverlay)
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
            editOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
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

        Publishers.CombineLatest3(vm.$previewRow, vm.$previewFullImage, vm.$previewFullText)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] row, image, text in
                self?.syncPreviewOverlay(row: row, fullImage: image, fullText: text)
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
        }
    }

    private func syncAll() {
        guard let vm else { return }
        syncSearchField(query: vm.query)
        syncFilterPills(activeFilter: vm.filter)
        syncListAndCounts()
        syncPreviewOverlay(row: vm.previewRow, fullImage: vm.previewFullImage, fullText: vm.previewFullText)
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
        countPill.setCount(rows.count)
        let isEmpty = rows.isEmpty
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
        let isSearchingOrFiltering = !(vm?.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || (vm?.filter ?? "all") != "all"
        if isSearchingOrFiltering {
            emptyStateView.configure(
                symbol: PinClipIcons.search,
                title: locale.str(L10n.Clipboard.noResult),
                subtitle: locale.str(L10n.Clipboard.noResultHint)
            )
        } else {
            emptyStateView.configure(
                symbol: PinClipIcons.clipboard,
                title: locale.str(L10n.Clipboard.empty),
                subtitle: locale.str(L10n.Clipboard.emptyHint)
            )
        }
    }

    private func syncPreviewOverlay(row: ClipRowPresentation?, fullImage: NSImage?, fullText: String?) {
        guard let row else {
            previewOverlay.isHidden = true
            previewOverlay.clear()
            return
        }
        previewOverlay.update(row: row, fullImage: fullImage, fullText: fullText, locale: locale)
        previewOverlay.isHidden = false
    }

    // MARK: - Edit & Paste Overlay

    private func beginEdit(row: ClipRowPresentation) {
        guard let vm, !row.item.isImage else { return }
        vm.closePreview()
        previewOverlay.isHidden = true
        editingItemId = row.id
        editOverlay.present(text: row.item.content, isCode: row.visualKind == .code, locale: locale)
        editOverlay.isHidden = false
        vm.beginEditing()
        if row.item.isContentTruncated {
            vm.loadFullContent(for: row.item) { [weak self] full in
                guard let self, self.editingItemId == row.id, !self.editOverlay.isHidden else { return }
                self.editOverlay.replaceTextIfUnedited(full)
            }
        }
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

    private func refreshLocalizedStrings() {
        searchField.placeholderString = locale.str(L10n.Clipboard.searchPlaceholder)
        filterButtons["all"]?.setTitle(locale.str(L10n.Clipboard.filterAll))
        filterButtons["text"]?.setTitle(
            locale.str(L10n.Clipboard.filterText),
            dotColor: DesignTokens.ContentType.text
        )
        filterButtons["image"]?.setTitle(
            locale.str(L10n.Clipboard.filterImage),
            dotColor: DesignTokens.ContentType.image
        )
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
    }

    // MARK: - Actions & NSTextFieldDelegate

    @objc private func handleClearQuery() {
        vm?.query = ""
        focusSearchField()
    }

    @objc private func handleFilterTap(_ sender: FilterPillButton) {
        vm?.filter = sender.filterTag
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
    var onPaste: ((ClipItem) -> Void)?

    private var currentRow: ClipRowPresentation?

    private let scrimView = NSView()
    private let cardBackdrop = NSVisualEffectView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let headerDivider = NSView()
    private let footerDivider = NSView()

    private let bodyHost = NSView()
    private let imageView = NonExpandingImageView()
    private let spinner = NSProgressIndicator()
    private let textScrollView = NSScrollView()
    private let textView = NSTextView()

    private let metaLabel = NSTextField(labelWithString: "")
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

        textScrollView.drawsBackground = false
        textScrollView.hasVerticalScroller = true
        textScrollView.autohidesScrollers = true
        textScrollView.borderType = .noBorder
        textScrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textColor = DesignTokens.Theme.Text.primary.dynamic
        textView.textContainerInset = NSSize(width: 10, height: 12)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textScrollView.documentView = textView
        bodyHost.addSubview(textScrollView)

        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        cardBackdrop.addSubview(footerDivider)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        metaLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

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

        footer.addSubview(metaLabel)
        footer.addSubview(translateButton)
        footer.addSubview(pasteButton)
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

            textScrollView.topAnchor.constraint(equalTo: bodyHost.topAnchor),
            textScrollView.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            textScrollView.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            textScrollView.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor),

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
            pasteButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            pasteButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            translateButton.trailingAnchor.constraint(equalTo: pasteButton.leadingAnchor, constant: -8),
            translateButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
    }

    func update(row: ClipRowPresentation, fullImage: NSImage?, fullText: String?, locale: ThemeLocaleService) {
        currentRow = row
        titleLabel.stringValue = locale.str(L10n.Clipboard.previewTitle)
        timeLabel.stringValue = locale.isChinese ? row.relativeTimeZh : row.relativeTimeEn
        translateButton.title = locale.str(L10n.Translate.action)
        pasteButton.title = locale.str(L10n.Clipboard.pasteEnter)

        if row.item.isImage {
            textScrollView.isHidden = true
            translateButton.isHidden = true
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
            spinner.stopAnimation(nil)
            imageView.image = nil
            imageView.isHidden = true
            textScrollView.isHidden = false
            translateButton.isHidden = false
            textView.font = row.visualKind == .code
                ? .monospacedSystemFont(ofSize: 12, weight: .regular)
                : .systemFont(ofSize: 13)
            let displayText = fullText ?? row.item.content
            if textView.string != displayText {
                textView.string = displayText
                textView.scrollToBeginningOfDocument(nil)
            }
            metaLabel.stringValue = "\(row.charCount) \(locale.str(L10n.Clipboard.unitChars))"
        }
    }

    func clear() {
        currentRow = nil
        spinner.stopAnimation(nil)
        imageView.image = nil
        textView.string = ""
    }

    func refreshAppearance() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        // Dim overlay: intentionally a fixed black alpha in both appearances (no palette token).
        scrimView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        cardBackdrop.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        headerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
        footerDivider.layer?.backgroundColor = DesignTokens.Theme.Border.divider.cgColor(isDark: isDark)
    }

    @objc private func handleScrimClick() {
        onClose?()
    }

    @objc private func handleCloseTap() {
        onClose?()
    }

    @objc private func handleTranslateTap() {
        if let item = currentRow?.item {
            onTranslate?(item)
        }
    }

    @objc private func handlePasteTap() {
        if let item = currentRow?.item {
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
