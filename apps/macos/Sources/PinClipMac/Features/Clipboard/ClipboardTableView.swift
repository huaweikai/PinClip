import AppKit

struct ClipboardTableActions {
    let onSelect: (Int64) -> Void
    let onPaste: (ClipItem) -> Void
    let onPreview: (ClipRowPresentation) -> Void
    let onOpenURL: (URL) -> Void
    let onPin: (ClipItem) -> Void
    let onTranslate: (ClipItem) -> Void
    let onAnnotateImage: (ClipItem) -> Void
    let onDelete: (ClipItem) -> Void
    let onEdit: (ClipRowPresentation) -> Void
    let onRequestFullText: (ClipItem) -> String?
}

/// Pure AppKit `NSTableView` container with physical cell reuse pool (~8-10 views total),
/// O(1) cached row heights, single-tracker hover detection, and zero SwiftUI dependency.
final class ClipboardListContainerView: NSView {
    /// Horizontal inset of the card inside its row (kept in sync with `ClipboardCardCellView.layout`).
    static let cardInsetX: CGFloat = 10

    private let scrollView = NSScrollView()
    private let table = HoverTrackingTableView()
    var isTableFocused: Bool { window?.firstResponder === table }
    private let coordinator: Coordinator

    /// ⭐2 Selection is a SINGLE overlay layer above the table — never painted per cell.
    private let selectionOverlay = SelectionOverlayView()
    private let selectionIndicator = AuroraIndicatorLayer(style: .row)
    private var lastIndicatorTarget: CGRect = .zero
    private var boundsObserver: NSObjectProtocol?

    init(actions: ClipboardTableActions) {
        self.coordinator = Coordinator(actions: actions)
        super.init(frame: .zero)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        table.backgroundColor = .clear
        table.headerView = nil
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 6)
        table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = false
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.focusRingType = .none
        table.style = .plain

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ClipCardColumn"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        coordinator.tableView = table
        table.delegate = coordinator
        table.dataSource = coordinator
        table.target = coordinator
        table.action = #selector(Coordinator.handleSingleClick)
        table.doubleAction = #selector(Coordinator.handleDoubleClick)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.onHoverRowChanged = { [weak coordinator] oldRow, newRow in
            coordinator?.handleHoverChanged(oldRow: oldRow, newRow: newRow)
        }

        scrollView.documentView = table
        addSubview(scrollView)

        selectionOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(selectionOverlay)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            selectionOverlay.topAnchor.constraint(equalTo: scrollView.topAnchor),
            selectionOverlay.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            selectionOverlay.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            selectionOverlay.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])

        selectionIndicator.applyColors(isDark: ThemeColor.isDark(effectiveAppearance))
        selectionIndicator.install(into: selectionOverlay.layer!)

        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            // Scrolling must track exactly — never queue a spring here.
            self?.updateSelectionIndicator(animated: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        selectionIndicator.applyColors(isDark: ThemeColor.isDark(effectiveAppearance))
    }

    override func layout() {
        super.layout()
        updateSelectionIndicator(animated: false)
    }

    private func updateSelectionIndicator(animated: Bool) {
        guard let table = coordinator.tableView,
              let selectedId = coordinator.selectedId,
              let idx = coordinator.rows.firstIndex(where: { $0.id == selectedId }) else {
            selectionIndicator.setVisible(false)
            lastIndicatorTarget = .zero
            return
        }

        let rowRect = table.rect(ofRow: idx)
        guard rowRect.width > 0, rowRect.height > 0 else {
            selectionIndicator.setVisible(false)
            return
        }

        let cardRect = NSRect(
            x: rowRect.minX + Self.cardInsetX,
            y: rowRect.minY,
            width: rowRect.width - Self.cardInsetX * 2,
            height: rowRect.height
        )
        let target = table.convert(cardRect, to: selectionOverlay)

        if !animated,
           abs(target.minX - lastIndicatorTarget.minX) < 0.5,
           abs(target.minY - lastIndicatorTarget.minY) < 0.5,
           abs(target.width - lastIndicatorTarget.width) < 0.5,
           abs(target.height - lastIndicatorTarget.height) < 0.5 {
            return
        }

        lastIndicatorTarget = target
        selectionIndicator.setFrame(target, animated: animated)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func sync(
        rows: [ClipRowPresentation],
        selectedId: Int64?,
        isChinese: Bool,
        actions: ClipboardTableActions
    ) {
        let outcome = coordinator.sync(
            rows: rows,
            selectedId: selectedId,
            isChinese: isChinese,
            actions: actions
        )
        updateSelectionIndicator(animated: outcome == .selectionChanged)
    }

    // MARK: - Vivid Glass Row Animations

    /// Cold-start stagger entrance for the first 6 visible rows (skipped on warm reopens).
    func animateColdStagger() {
        guard PinMotion.allowsFade else { return }
        let maxAnimated = min(DesignTokens.Motion.Duration.staggerMax, coordinator.rows.count)
        guard maxAnimated > 0 else { return }

        table.layoutSubtreeIfNeeded()
        for rowIdx in 0..<maxAnimated {
            guard let cell = table.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? ClipboardCardCellView else {
                continue
            }
            let delay = PinMotion.staggerDelay(index: rowIdx, maxAnimated: maxAnimated)
            cell.playEntrance(delay: delay, slideDistance: 8, flashAurora: false)
        }
    }

    /// Slides newly captured clipboard items in and flashes their card border once with aurora color.
    func animateArrival(ids: Set<Int64>) {
        guard PinMotion.allowsFade, !ids.isEmpty else { return }
        table.layoutSubtreeIfNeeded()
        for (idx, row) in coordinator.rows.enumerated() where ids.contains(row.id) {
            guard let cell = table.view(atColumn: 0, row: idx, makeIfNecessary: false) as? ClipboardCardCellView else {
                continue
            }
            cell.playEntrance(delay: 0, slideDistance: -10, flashAurora: true)
        }
    }

    /// Fade + slide-left delete animation before removing the item from core.
    func animateDelete(itemId: Int64, completion: @escaping () -> Void) {
        guard PinMotion.allowsFade,
              let idx = coordinator.rows.firstIndex(where: { $0.id == itemId }),
              let cell = table.view(atColumn: 0, row: idx, makeIfNecessary: false) as? ClipboardCardCellView else {
            completion()
            return
        }
        cell.playDeleteExit(completion: completion)
    }

    /// Bouncy pop on the pinned star badge after pinning/unpinning.
    func animatePinPop(itemId: Int64) {
        guard PinMotion.allowsTransform,
              let idx = coordinator.rows.firstIndex(where: { $0.id == itemId }),
              let cell = table.view(atColumn: 0, row: idx, makeIfNecessary: false) as? ClipboardCardCellView else {
            return
        }
        cell.playPinPop()
    }

    /// Brief 110ms aurora highlight flash on the pasted row before hiding the panel.
    func animatePasteFlash(itemId: Int64, completion: @escaping () -> Void) {
        guard PinMotion.allowsFade,
              let idx = coordinator.rows.firstIndex(where: { $0.id == itemId }),
              let cell = table.view(atColumn: 0, row: idx, makeIfNecessary: false) as? ClipboardCardCellView else {
            completion()
            return
        }
        cell.playPasteFlash(completion: completion)
    }

    func teardown() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        selectionIndicator.removeFromSuperlayer()
        table.onHoverRowChanged = nil
        table.delegate = nil
        table.dataSource = nil
        table.target = nil
        table.reloadData()
        scrollView.documentView = nil
        coordinator.teardown()
    }

    // MARK: - Coordinator (NSTableViewDataSource + Delegate)

    enum SyncOutcome {
        case dataChanged
        case selectionChanged
        case unchanged
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        fileprivate weak var tableView: HoverTrackingTableView?
        private var actions: ClipboardTableActions
        fileprivate var rows: [ClipRowPresentation] = []
        fileprivate var selectedId: Int64?
        private var isChinese: Bool = true
        private var hoveredRow: Int = -1
        private var heightCache: [Int64: CGFloat] = [:]

        init(actions: ClipboardTableActions) {
            self.actions = actions
        }

        func teardown() {
            rows.removeAll(keepingCapacity: false)
            heightCache.removeAll(keepingCapacity: false)
            selectedId = nil
            hoveredRow = -1
            tableView = nil
        }

        @discardableResult
        func sync(
            rows nextRows: [ClipRowPresentation],
            selectedId nextSelectedId: Int64?,
            isChinese nextIsChinese: Bool,
            actions nextActions: ClipboardTableActions
        ) -> SyncOutcome {
            self.actions = nextActions
            let dataChanged = (nextRows != self.rows) || (nextIsChinese != self.isChinese)
            let prevSelectedId = self.selectedId
            self.selectedId = nextSelectedId
            self.isChinese = nextIsChinese

            guard let table = tableView else {
                self.rows = nextRows
                return .dataChanged
            }

            if dataChanged {
                self.rows = nextRows
                heightCache.removeAll(keepingCapacity: true)
                hoveredRow = -1
                table.resetHoverTracking()
                table.reloadData()
                if let sel = nextSelectedId, let idx = nextRows.firstIndex(where: { $0.id == sel }) {
                    table.scrollRowToVisible(idx)
                }
                return .dataChanged
            } else if prevSelectedId != nextSelectedId {
                // O(1) surgical update: only touch the 2 cells whose selection changed
                if let prev = prevSelectedId, let oldIdx = rows.firstIndex(where: { $0.id == prev }) {
                    refreshVisibleCell(at: oldIdx)
                }
                if let next = nextSelectedId, let newIdx = rows.firstIndex(where: { $0.id == next }) {
                    refreshVisibleCell(at: newIdx)
                    table.scrollRowToVisible(newIdx)
                }
                return .selectionChanged
            }
            return .unchanged
        }

        func handleHoverChanged(oldRow: Int, newRow: Int) {
            hoveredRow = newRow
            if oldRow >= 0 && oldRow < rows.count {
                refreshVisibleCell(at: oldRow)
            }
            if newRow >= 0 && newRow < rows.count {
                refreshVisibleCell(at: newRow)
            }
        }

        private func refreshVisibleCell(at rowIndex: Int) {
            guard let table = tableView,
                  rowIndex >= 0 && rowIndex < rows.count,
                  let cell = table.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? ClipboardCardCellView else {
                return
            }
            let row = rows[rowIndex]
            cell.updateInteractiveState(
                isSelected: row.id == selectedId,
                isHovered: rowIndex == hoveredRow
            )
        }

        @objc func handleSingleClick() {
            guard let table = tableView else { return }
            let clicked = table.clickedRow
            guard clicked >= 0 && clicked < rows.count else { return }
            let id = rows[clicked].id
            if id != selectedId {
                actions.onSelect(id)
            }
        }

        @objc func handleDoubleClick() {
            guard let table = tableView else { return }
            let clicked = table.clickedRow
            guard clicked >= 0 && clicked < rows.count else { return }
            actions.onPaste(rows[clicked].item)
        }

        // MARK: NSTableViewDataSource & NSTableViewDelegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow rowIndex: Int) -> CGFloat {
            guard rowIndex >= 0 && rowIndex < rows.count else { return 64 }
            let row = rows[rowIndex]
            if let cached = heightCache[row.id] {
                return cached
            }
            let computed = Self.computeHeight(for: row, contentWidth: max(260, tableView.bounds.width - 42))
            heightCache[row.id] = computed
            return computed
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row rowIndex: Int) -> NSView? {
            guard rowIndex >= 0 && rowIndex < rows.count else { return nil }
            let cell = (tableView.makeView(withIdentifier: ClipboardCardCellView.reuseId, owner: nil) as? ClipboardCardCellView)
                ?? ClipboardCardCellView(frame: .zero)

            let row = rows[rowIndex]
            cell.configure(
                row: row,
                isSelected: row.id == selectedId,
                isHovered: rowIndex == hoveredRow,
                isChinese: isChinese,
                actions: actions
            )
            return cell
        }

        // The selected row can represent several native file URLs.

        func tableView(_ tableView: NSTableView, writeRowsWith rowIndexes: IndexSet, to pasteboard: NSPasteboard) -> Bool {
            guard let rowIndex = rowIndexes.first, rows.indices.contains(rowIndex) else { return false }
            let row = rows[rowIndex]
            if row.item.isImage {
                guard let path = row.item.image_path, FileManager.default.fileExists(atPath: path) else { return false }
                pasteboard.clearContents()
                return pasteboard.writeObjects([URL(fileURLWithPath: path) as NSURL])
            }
            if row.item.isFile {
                let paths = row.item.file_paths ?? row.item.content.components(separatedBy: .newlines)
                let urls = paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) as NSURL }
                guard !urls.isEmpty else { return false }
                pasteboard.clearContents()
                return pasteboard.writeObjects(urls)
            }
            var text = row.item.content
            if row.item.isContentTruncated, let full = actions.onRequestFullText(row.item), !full.isEmpty {
                text = full
            }
            guard !text.isEmpty else { return false }
            pasteboard.clearContents()
            return pasteboard.writeObjects([text as NSString])
        }

        private static func computeHeight(for row: ClipRowPresentation, contentWidth: CGFloat) -> CGFloat {
            switch row.visualKind {
            case .image:
                return 104
            case .file, .color, .url:
                return 68
            case .code:
                let lineCount = min(3, max(1, row.previewText.components(separatedBy: .newlines).count))
                return CGFloat(44 + lineCount * 15 + 10)
            case .text:
                let text = row.previewText as NSString
                let font = NSFont.systemFont(ofSize: 13)
                let rect = text.boundingRect(
                    with: NSSize(width: contentWidth, height: 56),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font]
                )
                let textH = min(54, max(18, ceil(rect.height)))
                return 42 + textH
            }
        }
    }
}

// MARK: - Single-Tracker Hover NSTableView

private final class HoverTrackingTableView: NSTableView {
    var onHoverRowChanged: ((_ oldRow: Int, _ newRow: Int) -> Void)?
    private var currentHoveredRow: Int = -1
    private var trackingAreaRef: NSTrackingArea?

    func resetHoverTracking() {
        currentHoveredRow = -1
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nextRow = row(at: pt)
        updateHover(to: nextRow)
    }

    override func mouseExited(with event: NSEvent) {
        updateHover(to: -1)
    }

    private func updateHover(to nextRow: Int) {
        guard nextRow != currentHoveredRow else { return }
        let old = currentHoveredRow
        currentHoveredRow = nextRow
        onHoverRowChanged?(old, nextRow)
    }
}

// MARK: - Pure AppKit Physically Reused Card Cell (Zero AutoLayout, Direct Frame Layout)

private final class ClipboardCardCellView: NSTableCellView {
    static let reuseId = NSUserInterfaceItemIdentifier("PinClipCardCell")

    private var currentRow: ClipRowPresentation?
    private var actions: ClipboardTableActions?
    private var isSelectedState: Bool = false
    private var isHoveredState: Bool = false
    private var representedImageId: Int64 = -1

    // Container card
    private let cardView = FlippedLayerView()

    // Top meta bar
    private let typePill = FlippedLayerView()
    private let typeDot = FlippedLayerView()
    private let typeLabel = makeLabel(size: 10, weight: .medium)
    private let pinBadge = NSImageView()
    private let metaLabel = makeLabel(size: 10.5, weight: .regular)
    private let quickKeycap = makeLabel(size: 10, weight: .medium, mono: true)

    // Action micro-buttons (shown on hover / selection; pure CALayer multi-part animations)
    private let previewBtn = PinAppKitIconButton(
        spec: PinVectorIcons.preview,
        iconSize: 13.5,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Text.primary.dynamic
    )
    private let openUrlBtn = PinAppKitIconButton(
        spec: PinVectorIcons.openExternal,
        iconSize: 13,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Accent.fg.dynamic,
        hoverBackground: DesignTokens.Theme.Accent.soft
    )
    private let translateBtn = PinAppKitIconButton(
        spec: PinVectorIcons.translate,
        iconSize: 13.5,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Accent.fg.dynamic,
        hoverBackground: DesignTokens.Theme.Accent.soft
    )
    private let annotateBtn = PinAppKitIconButton(
        spec: PinVectorIcons.redact,
        iconSize: 13.5,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Accent.fg.dynamic,
        hoverBackground: DesignTokens.Theme.Accent.soft
    )
    private let editBtn = PinAppKitIconButton(
        spec: PinVectorIcons.edit,
        iconSize: 13,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Accent.fg.dynamic,
        hoverBackground: DesignTokens.Theme.Accent.soft
    )
    private let pinBtn = PinAppKitIconButton(
        spec: PinVectorIcons.pin,
        iconSize: 13,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Status.warning.dynamic,
        hoverBackground: DesignTokens.Theme.Status.warningSoft
    )
    private let deleteBtn = PinAppKitIconButton(
        spec: PinVectorIcons.trash,
        iconSize: 13,
        restingTint: DesignTokens.Theme.Text.secondary.dynamic,
        hoverTint: DesignTokens.Theme.Status.danger.dynamic,
        hoverBackground: DesignTokens.Theme.Status.dangerSoft
    )

    // Content body views (mutually toggled without reallocation)
    private let codeBgView = FlippedLayerView()
    private let bodyLabel = makeLabel(size: 13, weight: .regular)
    private let thumbView = NSImageView()
    private let imageOcrLabel = makeLabel(size: 11.5, weight: .regular)

    private let colorSwatch = FlippedLayerView()
    private let colorHexLabel = makeLabel(size: 13.5, weight: .semibold, mono: true)
    private let colorRgbLabel = makeLabel(size: 10.5, weight: .regular, mono: true)

    private let urlIconBg = FlippedLayerView()
    private let urlIconView = NSImageView()
    private let urlHostLabel = makeLabel(size: 12.5, weight: .semibold)
    private let urlPathLabel = makeLabel(size: 11, weight: .regular)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseId
        wantsLayer = true
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupSubviews() {
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.cornerCurve = .continuous
        addSubview(cardView)

        // Type pill
        typePill.wantsLayer = true
        typePill.layer?.cornerRadius = 8
        typeDot.wantsLayer = true
        typeDot.layer?.cornerRadius = 2.5
        typePill.addSubview(typeDot)
        typePill.addSubview(typeLabel)
        cardView.addSubview(typePill)

        pinBadge.wantsLayer = true
        pinBadge.image = NSImage(systemSymbolName: PinClipIcons.pinFilled, accessibilityDescription: nil)
        pinBadge.contentTintColor = DesignTokens.Theme.Status.warning.dynamic
        pinBadge.imageScaling = .scaleProportionallyDown
        cardView.addSubview(pinBadge)

        metaLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        metaLabel.lineBreakMode = .byTruncatingTail
        cardView.addSubview(metaLabel)

        quickKeycap.alignment = .center
        quickKeycap.textColor = DesignTokens.Theme.Text.secondary.dynamic
        quickKeycap.wantsLayer = true
        quickKeycap.layer?.cornerRadius = 4
        cardView.addSubview(quickKeycap)

        // Action buttons
        previewBtn.onTap = { [weak self] in
            if let row = self?.currentRow { self?.actions?.onPreview(row) }
        }
        openUrlBtn.onTap = { [weak self] in
            if case .url(_, let url) = self?.currentRow?.visualKind {
                self?.actions?.onOpenURL(url)
            }
        }
        translateBtn.onTap = { [weak self] in
            if let item = self?.currentRow?.item { self?.actions?.onTranslate(item) }
        }
        annotateBtn.onTap = { [weak self] in
            if let item = self?.currentRow?.item { self?.actions?.onAnnotateImage(item) }
        }
        editBtn.onTap = { [weak self] in
            if let row = self?.currentRow { self?.actions?.onEdit(row) }
        }
        pinBtn.onTap = { [weak self] in
            if let item = self?.currentRow?.item { self?.actions?.onPin(item) }
        }
        deleteBtn.onTap = { [weak self] in
            if let item = self?.currentRow?.item { self?.actions?.onDelete(item) }
        }

        for btn in [previewBtn, openUrlBtn, annotateBtn, translateBtn, editBtn, pinBtn, deleteBtn] {
            cardView.addSubview(btn)
        }

        // Body: text / code
        codeBgView.wantsLayer = true
        codeBgView.layer?.cornerRadius = 7
        codeBgView.layer?.cornerCurve = .continuous
        cardView.addSubview(codeBgView)

        bodyLabel.maximumNumberOfLines = 3
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.cell?.wraps = true
        bodyLabel.cell?.truncatesLastVisibleLine = true
        cardView.addSubview(bodyLabel)

        // Body: image thumbnail + optional OCR snippet
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 7
        imageOcrLabel.maximumNumberOfLines = 3
        imageOcrLabel.lineBreakMode = .byTruncatingTail
        imageOcrLabel.cell?.wraps = true
        imageOcrLabel.cell?.truncatesLastVisibleLine = true
        imageOcrLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        cardView.addSubview(imageOcrLabel)
        thumbView.layer?.cornerCurve = .continuous
        thumbView.layer?.masksToBounds = true
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        cardView.addSubview(thumbView)

        // Body: color swatch
        colorSwatch.wantsLayer = true
        colorSwatch.layer?.cornerRadius = 7
        colorSwatch.layer?.cornerCurve = .continuous
        colorSwatch.layer?.borderWidth = 0.75
        colorRgbLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        cardView.addSubview(colorSwatch)
        cardView.addSubview(colorHexLabel)
        cardView.addSubview(colorRgbLabel)

        // Body: URL
        urlIconBg.wantsLayer = true
        urlIconBg.layer?.cornerRadius = 7
        urlIconBg.layer?.cornerCurve = .continuous
        urlIconView.image = NSImage(systemSymbolName: PinClipIcons.link, accessibilityDescription: nil)
        urlIconView.contentTintColor = DesignTokens.ContentType.link
        urlIconView.imageScaling = .scaleProportionallyDown
        urlIconBg.addSubview(urlIconView)
        urlHostLabel.lineBreakMode = .byTruncatingTail
        urlPathLabel.textColor = DesignTokens.Theme.Text.secondary.dynamic
        urlPathLabel.lineBreakMode = .byTruncatingMiddle
        cardView.addSubview(urlIconBg)
        cardView.addSubview(urlHostLabel)
        cardView.addSubview(urlPathLabel)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetTransientAnimations()
    }

    func resetTransientAnimations() {
        cardView.layer?.removeAllAnimations()
        cardView.layer?.transform = CATransform3DIdentity
        cardView.layer?.opacity = 1.0
        pinBadge.layer?.removeAllAnimations()
        for btn in [previewBtn, openUrlBtn, annotateBtn, translateBtn, editBtn, pinBtn, deleteBtn] {
            btn.resetAnimations()
        }
    }

    func playEntrance(delay: TimeInterval, slideDistance: CGFloat, flashAurora: Bool) {
        guard let layer = cardView.layer else { return }
        layer.removeAnimation(forKey: "cell.enter.opacity")
        layer.removeAnimation(forKey: "cell.enter.y")

        let now = CACurrentMediaTime() + delay
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.0
        opacityAnim.toValue = 1.0
        opacityAnim.duration = DesignTokens.Motion.Duration.normal
        opacityAnim.beginTime = now
        opacityAnim.fillMode = .backwards
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.opacity = 1.0
        layer.add(opacityAnim, forKey: "cell.enter.opacity")

        if PinMotion.allowsTransform && abs(slideDistance) > 0.5 {
            var from = CATransform3DIdentity
            from = CATransform3DTranslate(from, 0, slideDistance, 0)
            let spring = PinMotion.springAnimation(
                DesignTokens.Motion.Spring.gentle,
                keyPath: "transform",
                from: NSValue(caTransform3D: from),
                to: NSValue(caTransform3D: CATransform3DIdentity)
            )
            spring.beginTime = now
            spring.fillMode = .backwards
            layer.transform = CATransform3DIdentity
            layer.add(spring, forKey: "cell.enter.y")
        }

        if flashAurora {
            let isDark = ThemeColor.isDark(effectiveAppearance)
            let resting = (isHoveredState ? DesignTokens.Theme.Border.strong : DesignTokens.Theme.Border.hairline)
                .cgColor(isDark: isDark)
            let flash = DesignTokens.Aurora.mid.cgColor(isDark: isDark)
            PinMotion.flashBorder(layer: layer, flashColor: flash, restingColor: resting, restingWidth: 0.75)
        }
    }

    func playDeleteExit(completion: @escaping () -> Void) {
        guard let layer = cardView.layer else {
            completion()
            return
        }
        let duration = DesignTokens.Motion.Duration.fast
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.presentation()?.opacity ?? 1.0
        fade.toValue = 0.0
        fade.duration = duration
        fade.timingFunction = PinMotion.exitTimingFunction
        layer.opacity = 0.0
        layer.add(fade, forKey: "cell.delete.opacity")

        if PinMotion.allowsTransform {
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = 0.0
            slide.toValue = -26.0
            slide.duration = duration
            slide.timingFunction = PinMotion.exitTimingFunction
            layer.transform = CATransform3DMakeTranslation(-26, 0, 0)
            layer.add(slide, forKey: "cell.delete.x")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.resetTransientAnimations()
            completion()
        }
    }

    func playPinPop() {
        if !pinBadge.isHidden {
            PinMotion.pop(layer: pinBadge.layer, peakScale: 1.35)
        }
        if !pinBtn.isHidden {
            PinMotion.pop(layer: pinBtn.layer, peakScale: 1.24)
        }
    }

    func playPasteFlash(completion: @escaping () -> Void) {
        guard let layer = cardView.layer else {
            completion()
            return
        }
        let isDark = ThemeColor.isDark(effectiveAppearance)
        let resting = (isHoveredState ? DesignTokens.Theme.Border.strong : DesignTokens.Theme.Border.hairline)
            .cgColor(isDark: isDark)
        let flash = DesignTokens.Aurora.start.cgColor(isDark: isDark)
        let highlightBg = DesignTokens.Theme.Accent.soft.cgColor(isDark: isDark)
        let restingBg = (isHoveredState ? DesignTokens.Theme.Card.hover : DesignTokens.Theme.Card.rest)
            .cgColor(isDark: isDark)

        let duration: TimeInterval = 0.115
        let bgAnim = CAKeyframeAnimation(keyPath: "backgroundColor")
        bgAnim.values = [restingBg, highlightBg, restingBg]
        bgAnim.duration = duration
        layer.add(bgAnim, forKey: "cell.paste.bg")

        let borderAnim = CAKeyframeAnimation(keyPath: "borderColor")
        borderAnim.values = [resting, flash, resting]
        borderAnim.duration = duration
        layer.add(borderAnim, forKey: "cell.paste.border")

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            completion()
        }
    }

    func configure(
        row: ClipRowPresentation,
        isSelected: Bool,
        isHovered: Bool,
        isChinese: Bool,
        actions: ClipboardTableActions
    ) {
        resetTransientAnimations()
        self.currentRow = row
        self.actions = actions
        self.isSelectedState = isSelected
        self.isHoveredState = isHovered

        // Meta bar
        let (typeText, tintColor): (String, NSColor) = {
            switch row.visualKind {
            case .image:
                return (L10n.Clipboard.kindImage.resolve(isChinese: isChinese), DesignTokens.ContentType.image)
            case .file:
                return (L10n.Clipboard.kindFile.resolve(isChinese: isChinese), DesignTokens.ContentType.link)
            case .color(_, let r, let g, let b, let a):
                // Color rows show the captured color itself as the badge tint.
                return (
                    L10n.Clipboard.kindColor.resolve(isChinese: isChinese),
                    NSColor(srgbRed: r, green: g, blue: b, alpha: max(a, 0.35))
                )
            case .url:
                return (L10n.Clipboard.kindLink.resolve(isChinese: isChinese), DesignTokens.ContentType.link)
            case .code:
                return (L10n.Clipboard.kindCode.resolve(isChinese: isChinese), DesignTokens.ContentType.code)
            case .text:
                return (L10n.Clipboard.kindText.resolve(isChinese: isChinese), DesignTokens.ContentType.text)
            }
        }()

        typeLabel.stringValue = typeText
        typeLabel.textColor = tintColor
        typeDot.layer?.backgroundColor = tintColor.cgColor
        typePill.layer?.backgroundColor = tintColor.withAlphaComponent(0.11).cgColor

        pinBadge.isHidden = !row.item.pinned

        let timeStr = isChinese ? row.relativeTimeZh : row.relativeTimeEn
        let metricStr = isChinese ? row.metricZh : row.metricEn
        var metaStr = metricStr.isEmpty ? timeStr : "\(timeStr) \(metricStr)"
        if let app = row.sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            metaStr = "\(app) · \(metaStr)"
        }
        if row.item.hasDynamicPlaceholders {
            metaStr = "[\(L10n.Clipboard.snippetTplBadge.resolve(isChinese: isChinese))] · \(metaStr)"
        }
        if let note = row.item.note, !note.isEmpty {
            metaStr = "★ \(note) · \(metaStr)"
        }
        metaLabel.stringValue = metaStr

        if let qIdx = row.quickIndex {
            quickKeycap.stringValue = "⌘\(qIdx)"
        } else {
            quickKeycap.stringValue = ""
        }

        // Action tooltips & icon states
        previewBtn.toolTip = L10n.Clipboard.tooltipPreview.resolve(isChinese: isChinese)
        openUrlBtn.toolTip = L10n.Clipboard.tooltipOpenUrl.resolve(isChinese: isChinese)
        annotateBtn.toolTip = L10n.Clipboard.annotateImage.resolve(isChinese: isChinese)
        translateBtn.toolTip = L10n.Translate.action.resolve(isChinese: isChinese)
        editBtn.toolTip = L10n.Clipboard.tooltipEdit.resolve(isChinese: isChinese)
        pinBtn.toolTip = L10n.Clipboard.tooltipPin.resolve(isChinese: isChinese)
        pinBtn.update(
            spec: row.item.pinned ? PinVectorIcons.pinFilled : PinVectorIcons.pin,
            restingTint: row.item.pinned
                ? DesignTokens.Theme.Status.warning.dynamic
                : DesignTokens.Theme.Text.secondary.dynamic,
            hoverTint: DesignTokens.Theme.Status.warning.dynamic,
            hoverBackground: DesignTokens.Theme.Status.warningSoft,
            activeBackground: row.item.pinned ? DesignTokens.Theme.Status.warningSoft : nil
        )
        deleteBtn.toolTip = L10n.Clipboard.tooltipDelete.resolve(isChinese: isChinese)

        // Toggle body views cleanly
        codeBgView.isHidden = true
        bodyLabel.isHidden = true
        thumbView.isHidden = true
        imageOcrLabel.isHidden = true
        colorSwatch.isHidden = true
        colorHexLabel.isHidden = true
        colorRgbLabel.isHidden = true
        urlIconBg.isHidden = true
        urlHostLabel.isHidden = true
        urlPathLabel.isHidden = true

        switch row.visualKind {
        case .image:
            thumbView.isHidden = false
            representedImageId = row.id
            if let path = row.item.thumbnail_path ?? row.item.image_path {
                if let cached = ThumbnailCache.shared.cachedImage(for: path) {
                    thumbView.image = cached
                } else {
                    thumbView.image = nil
                    let expectedId = row.id
                    ThumbnailCache.shared.loadThumbnail(path: path, maxPixelSize: 220) { [weak self] img in
                        guard let self, self.representedImageId == expectedId else { return }
                        self.thumbView.image = img
                    }
                }
            } else {
                thumbView.image = nil
            }
            if let ocrText = row.item.ocr_text, !ocrText.isEmpty {
                imageOcrLabel.isHidden = false
                let font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
                let boldFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                imageOcrLabel.attributedStringValue = Self.highlightedPreview(
                    ocrText,
                    terms: row.highlightTerms,
                    font: font,
                    boldFont: boldFont,
                    baseColor: DesignTokens.Theme.Text.secondary.dynamic
                )
            }

        case .color(let hexDisplay, let r, let g, let b, let a):
            colorSwatch.isHidden = false
            colorHexLabel.isHidden = false
            colorRgbLabel.isHidden = false
            colorSwatch.layer?.backgroundColor = NSColor(srgbRed: r, green: g, blue: b, alpha: a).cgColor
            colorHexLabel.stringValue = hexDisplay
            colorRgbLabel.stringValue = "RGB(\(Int(round(r * 255))), \(Int(round(g * 255))), \(Int(round(b * 255))))"

        case .file(_, let firstPath):
            urlIconBg.isHidden = false
            urlHostLabel.isHidden = false
            urlPathLabel.isHidden = false
            urlIconView.image = NSImage(systemSymbolName: PinClipIcons.folder, accessibilityDescription: nil)
            let nameFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            urlHostLabel.attributedStringValue = Self.highlightedPreview(
                row.previewText,
                terms: row.highlightTerms,
                font: nameFont,
                boldFont: NSFont.systemFont(ofSize: 12.5, weight: .bold)
            )
            let dirPath = URL(fileURLWithPath: firstPath).deletingLastPathComponent().path
            let pathFont = NSFont.systemFont(ofSize: 11, weight: .regular)
            urlPathLabel.attributedStringValue = Self.highlightedPreview(
                dirPath,
                terms: row.highlightTerms,
                font: pathFont,
                boldFont: NSFont.systemFont(ofSize: 11, weight: .semibold),
                baseColor: DesignTokens.Theme.Text.secondary.dynamic
            )

        case .url(let host, _):
            urlIconBg.isHidden = false
            urlHostLabel.isHidden = false
            urlPathLabel.isHidden = false
            urlIconView.image = NSImage(systemSymbolName: PinClipIcons.link, accessibilityDescription: nil)
            let hostFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            urlHostLabel.attributedStringValue = Self.highlightedPreview(
                host,
                terms: row.highlightTerms,
                font: hostFont,
                boldFont: NSFont.systemFont(ofSize: 12.5, weight: .bold)
            )
            let pathFont = NSFont.systemFont(ofSize: 11, weight: .regular)
            urlPathLabel.attributedStringValue = Self.highlightedPreview(
                row.previewText,
                terms: row.highlightTerms,
                font: pathFont,
                boldFont: NSFont.systemFont(ofSize: 11, weight: .semibold),
                baseColor: DesignTokens.Theme.Text.secondary.dynamic
            )

        case .code:
            codeBgView.isHidden = false
            bodyLabel.isHidden = false
            let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            let boldFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
            bodyLabel.font = font
            bodyLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
            bodyLabel.attributedStringValue = Self.highlightedPreview(row.previewText, terms: row.highlightTerms, font: font, boldFont: boldFont)

        case .text:
            bodyLabel.isHidden = false
            let font = NSFont.systemFont(ofSize: 13, weight: .regular)
            let boldFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
            bodyLabel.font = font
            bodyLabel.textColor = DesignTokens.Theme.Text.primary.dynamic
            bodyLabel.attributedStringValue = Self.highlightedPreview(row.previewText, terms: row.highlightTerms, font: font, boldFont: boldFont)
        }

        applyVisualChrome()
        needsLayout = true
    }

    func updateInteractiveState(isSelected: Bool, isHovered: Bool) {
        guard isSelected != isSelectedState || isHovered != isHoveredState else { return }
        isSelectedState = isSelected
        isHoveredState = isHovered
        applyVisualChrome(animated: true)
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualChrome()
    }

    private func applyVisualChrome(animated: Bool = false) {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        let card = isHoveredState ? DesignTokens.Theme.Card.hover : DesignTokens.Theme.Card.rest
        let border = isHoveredState ? DesignTokens.Theme.Border.strong : DesignTokens.Theme.Border.hairline

        // Selection is NOT painted here — a single AuroraIndicatorLayer overlay owns it.
        let cardColor = card.cgColor(isDark: isDark)
        let borderColor = border.cgColor(isDark: isDark)
        cardView.layer?.backgroundColor = cardColor
        cardView.layer?.borderColor = borderColor
        cardView.layer?.borderWidth = 0.75

        if animated && PinMotion.allowsTransform {
            // Hover / unhover: motion.instant color cross-fade, driven by the table-level tracker.
            let duration = DesignTokens.Motion.Duration.instant
            addColorAnimation(to: cardView.layer, keyPath: "backgroundColor", to: cardColor, duration: duration)
            addColorAnimation(to: cardView.layer, keyPath: "borderColor", to: borderColor, duration: duration)
        }

        quickKeycap.layer?.backgroundColor = DesignTokens.Theme.Control.keycap.cgColor(isDark: isDark)
        codeBgView.layer?.backgroundColor = DesignTokens.Theme.Surface.base.cgColor(isDark: isDark)
        thumbView.layer?.backgroundColor = DesignTokens.Theme.Surface.base.cgColor(isDark: isDark)
        colorSwatch.layer?.borderColor = DesignTokens.Theme.Border.strong.cgColor(isDark: isDark)
        urlIconBg.layer?.backgroundColor = DesignTokens.ContentType.link.withAlphaComponent(0.12).cgColor

        let showActions = isHoveredState || isSelectedState
        let isImage = currentRow?.item.isImage == true
        let isFile = currentRow?.item.isFile == true
        let hasImagePath = !(currentRow?.item.image_path?.isEmpty ?? true)
        let canTranslate = !isFile && (!isImage || hasImagePath)
        let canAnnotate = isImage && hasImagePath
        let isUrl: Bool = {
            if case .url = currentRow?.visualKind { return true }
            return false
        }()

        previewBtn.isHidden = !showActions
        openUrlBtn.isHidden = !(showActions && isUrl)
        annotateBtn.isHidden = !(showActions && canAnnotate)
        translateBtn.isHidden = !(showActions && canTranslate)
        editBtn.isHidden = !showActions
        pinBtn.isHidden = !showActions
        deleteBtn.isHidden = !showActions
        quickKeycap.isHidden = showActions || (currentRow?.quickIndex == nil)
    }

    override func layout() {
        super.layout()
        let padX = ClipboardListContainerView.cardInsetX
        let cardFrame = NSRect(x: padX, y: 0, width: max(0, bounds.width - padX * 2), height: bounds.height)
        cardView.frame = cardFrame

        let innerX: CGFloat = 11
        let innerW = max(0, cardFrame.width - innerX * 2)
        let topY: CGFloat = 8

        // Type pill sizing
        typeLabel.sizeToFit()
        let pillW = ceil(typeLabel.frame.width) + 19
        typePill.frame = NSRect(x: innerX, y: topY + 1, width: pillW, height: 16)
        typeDot.frame = NSRect(x: 6, y: 5.5, width: 5, height: 5)
        typeLabel.frame = NSRect(x: 14, y: 1.5, width: ceil(typeLabel.frame.width), height: 13)

        var cursorX = typePill.frame.maxX + 6
        if !pinBadge.isHidden {
            pinBadge.frame = NSRect(x: cursorX, y: topY + 3, width: 12, height: 12)
            cursorX += 16
        }

        // Right-side action buttons or quick keycap
        var rightEdge = cardFrame.width - innerX
        if !deleteBtn.isHidden {
            let btns = [deleteBtn, pinBtn, editBtn, translateBtn, annotateBtn, openUrlBtn, previewBtn].filter { !$0.isHidden }
            for btn in btns {
                rightEdge -= 23
                btn.frame = NSRect(x: rightEdge, y: topY - 2, width: 22, height: 21)
                rightEdge -= 2
            }
        } else if !quickKeycap.isHidden {
            let kw: CGFloat = 28
            quickKeycap.frame = NSRect(x: rightEdge - kw, y: topY + 1, width: kw, height: 16)
            rightEdge -= (kw + 6)
        }

        let metaW = max(0, rightEdge - cursorX - 4)
        metaLabel.frame = NSRect(x: cursorX, y: topY + 2, width: metaW, height: 14)

        // Content body area
        let bodyY: CGFloat = 31
        let bodyH = max(0, cardFrame.height - bodyY - 9)

        if !thumbView.isHidden {
            thumbView.frame = NSRect(x: innerX, y: bodyY, width: 140, height: min(68, bodyH))
            if !imageOcrLabel.isHidden {
                let ocrX = innerX + 150
                imageOcrLabel.frame = NSRect(x: ocrX, y: bodyY + 2, width: max(0, innerW - 150), height: min(64, bodyH))
            }
        } else if !colorSwatch.isHidden {
            colorSwatch.frame = NSRect(x: innerX, y: bodyY, width: 28, height: 28)
            colorHexLabel.frame = NSRect(x: innerX + 38, y: bodyY - 1, width: max(0, innerW - 38), height: 16)
            colorRgbLabel.frame = NSRect(x: innerX + 38, y: bodyY + 15, width: max(0, innerW - 38), height: 14)
        } else if !urlIconBg.isHidden {
            urlIconBg.frame = NSRect(x: innerX, y: bodyY, width: 28, height: 28)
            urlIconView.frame = NSRect(x: 7, y: 7, width: 14, height: 14)
            urlHostLabel.frame = NSRect(x: innerX + 37, y: bodyY - 1, width: max(0, innerW - 37), height: 16)
            urlPathLabel.frame = NSRect(x: innerX + 37, y: bodyY + 15, width: max(0, innerW - 37), height: 14)
        } else if !codeBgView.isHidden {
            codeBgView.frame = NSRect(x: innerX, y: bodyY, width: innerW, height: bodyH)
            bodyLabel.frame = NSRect(x: innerX + 8, y: bodyY + 5, width: max(0, innerW - 16), height: max(0, bodyH - 10))
        } else if !bodyLabel.isHidden {
            bodyLabel.frame = NSRect(x: innerX, y: bodyY, width: innerW, height: bodyH)
        }
    }

    // MARK: - Helpers

    private func addColorAnimation(to layer: CALayer?, keyPath: String, to value: CGColor, duration: TimeInterval) {
        guard let layer else { return }
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
        anim.toValue = value
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(anim, forKey: "hover." + keyPath)
    }

    /// Renders search-hit terms in the accent color + bold variant of the card's font, mirroring the Windows panel.
    private static func highlightedPreview(
        _ text: String,
        terms: [String],
        font: NSFont,
        boldFont: NSFont,
        baseColor: NSColor = DesignTokens.Theme.Text.primary.dynamic
    ) -> NSAttributedString {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: baseColor]
        )
        guard !terms.isEmpty else { return attributed }
        let nsText = text as NSString
        let accent = DesignTokens.Theme.Accent.fg.dynamic
        for term in terms where !term.isEmpty {
            var searchRange = NSRange(location: 0, length: nsText.length)
            while searchRange.location < nsText.length {
                let found = nsText.range(of: term, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound { break }
                attributed.addAttributes([.foregroundColor: accent, .font: boldFont], range: found)
                searchRange.location = found.location + max(found.length, 1)
                searchRange.length = nsText.length - searchRange.location
            }
        }
        return attributed
    }

    private static func makeLabel(size: CGFloat, weight: NSFont.Weight, mono: Bool = false) -> NSTextField {
        let tf = NSTextField(labelWithString: "")
        tf.font = mono
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        tf.isEditable = false
        tf.isSelectable = false
        tf.isBezeled = false
        tf.drawsBackground = false
        return tf
    }
}

private final class FlippedLayerView: NSView {
    override var isFlipped: Bool { true }
}

/// Non-interactive overlay that hosts the selection indicator above the table.
/// Clips to the scroll view's visible rect and never intercepts mouse events.
private final class SelectionOverlayView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }
}
