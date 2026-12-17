import AppKit

struct ClipboardTableActions {
    let onSelect: (Int64) -> Void
    let onPaste: (ClipItem) -> Void
    let onPreview: (ClipRowPresentation) -> Void
    let onOpenURL: (URL) -> Void
    let onPin: (ClipItem) -> Void
    let onTranslate: (ClipItem) -> Void
    let onDelete: (ClipItem) -> Void
}

/// Pure AppKit `NSTableView` container with physical cell reuse pool (~8-10 views total),
/// O(1) cached row heights, single-tracker hover detection, and zero SwiftUI dependency.
final class ClipboardListContainerView: NSView {
    private let scrollView = NSScrollView()
    private let table = HoverTrackingTableView()
    private let coordinator: Coordinator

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
        table.onHoverRowChanged = { [weak coordinator] oldRow, newRow in
            coordinator?.handleHoverChanged(oldRow: oldRow, newRow: newRow)
        }

        scrollView.documentView = table
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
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
        coordinator.sync(rows: rows, selectedId: selectedId, isChinese: isChinese, actions: actions)
    }

    func teardown() {
        table.onHoverRowChanged = nil
        table.delegate = nil
        table.dataSource = nil
        table.target = nil
        table.reloadData()
        scrollView.documentView = nil
        coordinator.teardown()
    }

    // MARK: - Coordinator (NSTableViewDataSource + Delegate)

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        fileprivate weak var tableView: HoverTrackingTableView?
        private var actions: ClipboardTableActions
        private var rows: [ClipRowPresentation] = []
        private var selectedId: Int64?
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

        func sync(
            rows nextRows: [ClipRowPresentation],
            selectedId nextSelectedId: Int64?,
            isChinese nextIsChinese: Bool,
            actions nextActions: ClipboardTableActions
        ) {
            self.actions = nextActions
            let dataChanged = (nextRows != self.rows) || (nextIsChinese != self.isChinese)
            let prevSelectedId = self.selectedId
            self.selectedId = nextSelectedId
            self.isChinese = nextIsChinese

            guard let table = tableView else {
                self.rows = nextRows
                return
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
            } else if prevSelectedId != nextSelectedId {
                // O(1) surgical update: only touch the 2 cells whose selection changed
                if let prev = prevSelectedId, let oldIdx = rows.firstIndex(where: { $0.id == prev }) {
                    refreshVisibleCell(at: oldIdx)
                }
                if let next = nextSelectedId, let newIdx = rows.firstIndex(where: { $0.id == next }) {
                    refreshVisibleCell(at: newIdx)
                    table.scrollRowToVisible(newIdx)
                }
            }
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

        private static func computeHeight(for row: ClipRowPresentation, contentWidth: CGFloat) -> CGFloat {
            switch row.visualKind {
            case .image:
                return 104
            case .color, .url:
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

    // Action micro-buttons (shown on hover / selection)
    private let previewBtn = makeIconButton(symbol: "eye")
    private let openUrlBtn = makeIconButton(symbol: "safari")
    private let translateBtn = makeIconButton(symbol: PinClipIcons.translate)
    private let pinBtn = makeIconButton(symbol: PinClipIcons.pin)
    private let deleteBtn = makeIconButton(symbol: PinClipIcons.trash)

    // Content body views (mutually toggled without reallocation)
    private let codeBgView = FlippedLayerView()
    private let bodyLabel = makeLabel(size: 13, weight: .regular)
    private let thumbView = NSImageView()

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

        pinBadge.image = NSImage(systemSymbolName: PinClipIcons.pinFilled, accessibilityDescription: nil)
        pinBadge.contentTintColor = .systemOrange
        pinBadge.imageScaling = .scaleProportionallyDown
        cardView.addSubview(pinBadge)

        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        cardView.addSubview(metaLabel)

        quickKeycap.alignment = .center
        quickKeycap.textColor = .secondaryLabelColor
        quickKeycap.wantsLayer = true
        quickKeycap.layer?.cornerRadius = 4
        cardView.addSubview(quickKeycap)

        // Action buttons
        previewBtn.target = self
        previewBtn.action = #selector(tapPreview)
        openUrlBtn.target = self
        openUrlBtn.action = #selector(tapOpenUrl)
        translateBtn.target = self
        translateBtn.action = #selector(tapTranslate)
        pinBtn.target = self
        pinBtn.action = #selector(tapPin)
        deleteBtn.target = self
        deleteBtn.action = #selector(tapDelete)

        for btn in [previewBtn, openUrlBtn, translateBtn, pinBtn, deleteBtn] {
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

        // Body: image thumbnail
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 7
        thumbView.layer?.cornerCurve = .continuous
        thumbView.layer?.masksToBounds = true
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        cardView.addSubview(thumbView)

        // Body: color swatch
        colorSwatch.wantsLayer = true
        colorSwatch.layer?.cornerRadius = 7
        colorSwatch.layer?.cornerCurve = .continuous
        colorSwatch.layer?.borderWidth = 0.75
        colorRgbLabel.textColor = .secondaryLabelColor
        cardView.addSubview(colorSwatch)
        cardView.addSubview(colorHexLabel)
        cardView.addSubview(colorRgbLabel)

        // Body: URL
        urlIconBg.wantsLayer = true
        urlIconBg.layer?.cornerRadius = 7
        urlIconBg.layer?.cornerCurve = .continuous
        urlIconView.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        urlIconView.contentTintColor = .systemBlue
        urlIconView.imageScaling = .scaleProportionallyDown
        urlIconBg.addSubview(urlIconView)
        urlHostLabel.lineBreakMode = .byTruncatingTail
        urlPathLabel.textColor = .secondaryLabelColor
        urlPathLabel.lineBreakMode = .byTruncatingMiddle
        cardView.addSubview(urlIconBg)
        cardView.addSubview(urlHostLabel)
        cardView.addSubview(urlPathLabel)
    }

    func configure(
        row: ClipRowPresentation,
        isSelected: Bool,
        isHovered: Bool,
        isChinese: Bool,
        actions: ClipboardTableActions
    ) {
        self.currentRow = row
        self.actions = actions
        self.isSelectedState = isSelected
        self.isHoveredState = isHovered

        // Meta bar
        let (typeText, tintColor): (String, NSColor) = {
            switch row.visualKind {
            case .image: return (L10n.Clipboard.kindImage.resolve(isChinese: isChinese), .systemPurple)
            case .color: return (L10n.Clipboard.kindColor.resolve(isChinese: isChinese), .systemPink)
            case .url: return (L10n.Clipboard.kindLink.resolve(isChinese: isChinese), .systemBlue)
            case .code: return (L10n.Clipboard.kindCode.resolve(isChinese: isChinese), .systemIndigo)
            case .text: return (L10n.Clipboard.kindText.resolve(isChinese: isChinese), .secondaryLabelColor)
            }
        }()

        typeLabel.stringValue = typeText
        typeLabel.textColor = tintColor
        typeDot.layer?.backgroundColor = tintColor.cgColor
        typePill.layer?.backgroundColor = tintColor.withAlphaComponent(0.11).cgColor

        pinBadge.isHidden = !row.item.pinned

        let timeStr = isChinese ? row.relativeTimeZh : row.relativeTimeEn
        let metricStr = isChinese ? row.metricZh : row.metricEn
        metaLabel.stringValue = metricStr.isEmpty ? timeStr : "\(timeStr) \(metricStr)"

        if let qIdx = row.quickIndex {
            quickKeycap.stringValue = "⌘\(qIdx)"
        } else {
            quickKeycap.stringValue = ""
        }

        // Action tooltips & icon states
        previewBtn.toolTip = L10n.Clipboard.tooltipPreview.resolve(isChinese: isChinese)
        openUrlBtn.toolTip = L10n.Clipboard.tooltipOpenUrl.resolve(isChinese: isChinese)
        translateBtn.toolTip = L10n.Translate.action.resolve(isChinese: isChinese)
        pinBtn.toolTip = L10n.Clipboard.tooltipPin.resolve(isChinese: isChinese)
        pinBtn.image = NSImage(systemSymbolName: row.item.pinned ? PinClipIcons.pinFilled : PinClipIcons.pin, accessibilityDescription: nil)
        pinBtn.contentTintColor = row.item.pinned ? .systemOrange : .secondaryLabelColor
        deleteBtn.toolTip = L10n.Clipboard.tooltipDelete.resolve(isChinese: isChinese)
        deleteBtn.contentTintColor = NSColor.systemRed.withAlphaComponent(0.82)

        // Toggle body views cleanly
        codeBgView.isHidden = true
        bodyLabel.isHidden = true
        thumbView.isHidden = true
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

        case .color(let hexDisplay, let r, let g, let b, let a):
            colorSwatch.isHidden = false
            colorHexLabel.isHidden = false
            colorRgbLabel.isHidden = false
            colorSwatch.layer?.backgroundColor = NSColor(srgbRed: r, green: g, blue: b, alpha: a).cgColor
            colorHexLabel.stringValue = hexDisplay
            colorRgbLabel.stringValue = "RGB(\(Int(round(r * 255))), \(Int(round(g * 255))), \(Int(round(b * 255))))"

        case .url(let host, _):
            urlIconBg.isHidden = false
            urlHostLabel.isHidden = false
            urlPathLabel.isHidden = false
            urlHostLabel.stringValue = host
            urlPathLabel.stringValue = row.previewText

        case .code:
            codeBgView.isHidden = false
            bodyLabel.isHidden = false
            bodyLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            bodyLabel.textColor = .labelColor
            bodyLabel.stringValue = row.previewText

        case .text:
            bodyLabel.isHidden = false
            bodyLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
            bodyLabel.textColor = .labelColor
            bodyLabel.stringValue = row.previewText
        }

        applyVisualChrome()
        needsLayout = true
    }

    func updateInteractiveState(isSelected: Bool, isHovered: Bool) {
        guard isSelected != isSelectedState || isHovered != isHoveredState else { return }
        isSelectedState = isSelected
        isHoveredState = isHovered
        applyVisualChrome()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualChrome()
    }

    private func applyVisualChrome() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedState {
                cardView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.13).cgColor
                cardView.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
                cardView.layer?.borderWidth = 1.25
            } else if isHoveredState {
                cardView.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.92).cgColor
                cardView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
                cardView.layer?.borderWidth = 0.75
            } else {
                cardView.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
                cardView.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
                cardView.layer?.borderWidth = 0.75
            }

            quickKeycap.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.065).cgColor
            codeBgView.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            thumbView.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            colorSwatch.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
            urlIconBg.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.12).cgColor
        }

        let showActions = isHoveredState || isSelectedState
        let isImage = currentRow?.item.isImage == true
        let isUrl: Bool = {
            if case .url = currentRow?.visualKind { return true }
            return false
        }()

        previewBtn.isHidden = !showActions
        openUrlBtn.isHidden = !(showActions && isUrl)
        translateBtn.isHidden = !(showActions && !isImage)
        pinBtn.isHidden = !showActions
        deleteBtn.isHidden = !showActions
        quickKeycap.isHidden = showActions || (currentRow?.quickIndex == nil)
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 10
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
            let btns = [deleteBtn, pinBtn, translateBtn, openUrlBtn, previewBtn].filter { !$0.isHidden }
            for btn in btns {
                rightEdge -= 22
                btn.frame = NSRect(x: rightEdge, y: topY - 1, width: 21, height: 20)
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

    // MARK: - Actions

    @objc private func tapPreview() {
        if let row = currentRow { actions?.onPreview(row) }
    }

    @objc private func tapOpenUrl() {
        if case .url(_, let url) = currentRow?.visualKind {
            actions?.onOpenURL(url)
        }
    }

    @objc private func tapTranslate() {
        if let item = currentRow?.item { actions?.onTranslate(item) }
    }

    @objc private func tapPin() {
        if let item = currentRow?.item { actions?.onPin(item) }
    }

    @objc private func tapDelete() {
        if let item = currentRow?.item { actions?.onDelete(item) }
    }

    // MARK: - Helpers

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

    private static func makeIconButton(symbol: String) -> NSButton {
        let btn = NSButton()
        btn.isBordered = false
        btn.bezelStyle = .inline
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        btn.imageScaling = .scaleProportionallyDown
        btn.contentTintColor = .secondaryLabelColor
        return btn
    }
}

private final class FlippedLayerView: NSView {
    override var isFlipped: Bool { true }
}
