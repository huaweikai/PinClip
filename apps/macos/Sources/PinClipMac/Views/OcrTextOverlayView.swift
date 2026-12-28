import AppKit
import SwiftUI

/// WeChat-style invisible Live Text overlay backed by a single pure-AppKit view:
/// - Zero colored boxes or borders at rest (keeps the image completely clean)
/// - Native I-beam cursor when hovering over recognized text
/// - Cross-line drag selection with proportional CJK/Latin character mapping
/// - Translucent accent selection highlight (never covers underlying text opaquely)
/// - Supports double-click word select, triple-click line select, ⌘A, ⌘C, and right-click Copy
struct OcrTextOverlayView: View {
    let blocks: [OcrBlock]
    let imageRect: CGRect
    var showSelectionHighlight: Bool = false
    var isChinese: Bool = true
    var onCopyBlock: ((String) -> Void)? = nil

    var body: some View {
        CustomLiveTextOverlayRepresentable(
            blocks: blocks,
            imageRect: imageRect,
            isChinese: isChinese,
            onCopyText: onCopyBlock
        )
    }
}

private struct CustomLiveTextOverlayRepresentable: NSViewRepresentable {
    let blocks: [OcrBlock]
    let imageRect: CGRect
    let isChinese: Bool
    let onCopyText: ((String) -> Void)?

    func makeNSView(context: Context) -> CustomLiveTextOverlayNSView {
        let view = CustomLiveTextOverlayNSView()
        view.blocks = blocks
        view.imageRect = imageRect
        view.isChinese = isChinese
        view.onCopyText = onCopyText
        return view
    }

    func updateNSView(_ nsView: CustomLiveTextOverlayNSView, context: Context) {
        nsView.blocks = blocks
        nsView.imageRect = imageRect
        nsView.isChinese = isChinese
        nsView.onCopyText = onCopyText
    }
}

/// Pure-AppKit Live Text overlay shared by the pin, translation, and editor views.
final class CustomLiveTextOverlayNSView: NSView {
    private struct TextPosition: Comparable, Equatable {
        let blockIndex: Int
        let charOffset: Int // 0...chars.count

        static func < (lhs: TextPosition, rhs: TextPosition) -> Bool {
            if lhs.blockIndex != rhs.blockIndex {
                return lhs.blockIndex < rhs.blockIndex
            }
            return lhs.charOffset < rhs.charOffset
        }
    }

    private struct BlockLayout {
        let blockIndex: Int
        let text: String
        let chars: [Character]
        let rect: CGRect // top-left flipped coordinates inside `self`
        /// Normalized cumulative x stops (0.0 ... 1.0), length == chars.count + 1
        let charStops: [CGFloat]
    }

    var blocks: [OcrBlock] = [] {
        didSet {
            if blocks != oldValue {
                clearSelection()
                rebuildLayouts()
            }
        }
    }

    var imageRect: CGRect = .zero {
        didSet {
            if imageRect != oldValue {
                rebuildLayouts()
            }
        }
    }

    var isChinese: Bool = true
    var lockTextSelection: Bool = false
    var onCopyText: ((String) -> Void)?
    var onBlankAreaMouseDown: ((NSEvent) -> Void)?
    var appendContextMenuItems: ((NSMenu) -> Void)?

    private var layouts: [BlockLayout] = []
    private var selectionAnchor: TextPosition?
    private var selectionEnd: TextPosition?
    private var isDraggingSelection: Bool = false
    private var trackingAreaRef: NSTrackingArea?
    private var isHoveringText: Bool = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    var hasActiveSelection: Bool {
        guard let a = selectionAnchor, let b = selectionEnd else { return false }
        return a != b
    }

    func clearSelection() {
        guard selectionAnchor != nil || selectionEnd != nil else { return }
        selectionAnchor = nil
        selectionEnd = nil
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if imageRect.isEmpty && !bounds.isEmpty {
            imageRect = bounds
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let overText = !NSEvent.modifierFlags.contains(.option) && hitLayout(at: pt, padding: 3) != nil
        if overText != isHoveringText {
            isHoveringText = overText
            if overText {
                NSCursor.iBeam.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isHoveringText {
            isHoveringText = false
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        if NSEvent.modifierFlags.contains(.option) {
            onBlankAreaMouseDown?(event)
            return
        }

        guard let hit = hitLayout(at: pt, padding: 4) else {
            if lockTextSelection, let pos = nearestTextPosition(at: pt) {
                window?.makeFirstResponder(self)
                selectionAnchor = pos
                selectionEnd = pos
                isDraggingSelection = true
                needsDisplay = true
                return
            }
            clearSelection()
            onBlankAreaMouseDown?(event)
            return
        }

        window?.makeFirstResponder(self)

        if event.clickCount >= 3 {
            selectionAnchor = TextPosition(blockIndex: hit.blockIndex, charOffset: 0)
            selectionEnd = TextPosition(blockIndex: hit.blockIndex, charOffset: hit.chars.count)
            isDraggingSelection = false
            needsDisplay = true
            return
        }

        if event.clickCount == 2 {
            let offset = charOffset(in: hit, x: pt.x)
            let range = wordRange(in: hit.chars, around: offset)
            selectionAnchor = TextPosition(blockIndex: hit.blockIndex, charOffset: range.lowerBound)
            selectionEnd = TextPosition(blockIndex: hit.blockIndex, charOffset: range.upperBound)
            isDraggingSelection = false
            needsDisplay = true
            return
        }

        let pos = TextPosition(blockIndex: hit.blockIndex, charOffset: charOffset(in: hit, x: pt.x))
        selectionAnchor = pos
        selectionEnd = pos
        isDraggingSelection = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingSelection, selectionAnchor != nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if let pos = nearestTextPosition(at: pt) {
            if selectionEnd != pos {
                selectionEnd = pos
                needsDisplay = true
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingSelection = false
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command {
            let chars = event.charactersIgnoringModifiers?.lowercased()
            if chars == "c", hasActiveSelection {
                copy(nil)
                return
            }
            if chars == "a", !layouts.isEmpty {
                selectAll(nil)
                return
            }
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) {
        let text = selectedText()
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        PinMotion.haptic(.generic)
        onCopyText?(text)
    }

    override func selectAll(_ sender: Any?) {
        guard let first = layouts.first, let last = layouts.last else { return }
        selectionAnchor = TextPosition(blockIndex: first.blockIndex, charOffset: 0)
        selectionEnd = TextPosition(blockIndex: last.blockIndex, charOffset: last.chars.count)
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let hit = hitLayout(at: pt, padding: 4)

        let menu = NSMenu()
        if hasActiveSelection {
            let copyItem = NSMenuItem(
                title: L10n.Common.copy.resolve(isChinese: isChinese),
                action: #selector(copy(_:)),
                keyEquivalent: "c"
            )
            copyItem.target = self
            menu.addItem(copyItem)
        } else if let hit {
            let copyLine = NSMenuItem(
                title: L10n.Common.copy.resolve(isChinese: isChinese),
                action: #selector(copyClickedLine(_:)),
                keyEquivalent: ""
            )
            copyLine.target = self
            copyLine.representedObject = hit.text
            menu.addItem(copyLine)
        }

        if (hasActiveSelection || hit != nil) && !layouts.isEmpty {
            let selectAllItem = NSMenuItem(
                title: L10n.Pin.selectAll.resolve(isChinese: isChinese),
                action: #selector(selectAll(_:)),
                keyEquivalent: "a"
            )
            selectAllItem.target = self
            menu.addItem(selectAllItem)
        }

        if let appendContextMenuItems {
            if !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            appendContextMenuItems(menu)
        }

        return menu.items.isEmpty ? nil : menu
    }

    @objc private func copyClickedLine(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        PinMotion.haptic(.generic)
        onCopyText?(text)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let a = selectionAnchor, let b = selectionEnd, a != b else { return }
        let start = min(a, b)
        let end = max(a, b)

        let isDark = ThemeColor.isDark(effectiveAppearance)
        let highlight = DesignTokens.Theme.Accent.fill
            .resolved(isDark: isDark)
            .withAlphaComponent(0.32)
        highlight.setFill()

        for layout in layouts {
            guard layout.blockIndex >= start.blockIndex && layout.blockIndex <= end.blockIndex else {
                continue
            }
            let lo = (layout.blockIndex == start.blockIndex) ? start.charOffset : 0
            let hi = (layout.blockIndex == end.blockIndex) ? end.charOffset : layout.chars.count
            let clampedLo = min(max(0, lo), layout.chars.count)
            let clampedHi = min(max(clampedLo, hi), layout.chars.count)
            guard clampedHi > clampedLo else { continue }

            let x0 = layout.rect.minX + layout.charStops[clampedLo] * layout.rect.width
            let x1 = layout.rect.minX + layout.charStops[clampedHi] * layout.rect.width
            let selRect = CGRect(
                x: x0,
                y: layout.rect.minY - 1,
                width: max(2, x1 - x0),
                height: layout.rect.height + 2
            )
            let path = NSBezierPath(roundedRect: selRect, xRadius: 2.5, yRadius: 2.5)
            path.fill()
        }
    }

    // MARK: - Geometry & Text Extraction

    private func rebuildLayouts() {
        guard imageRect.width > 0, imageRect.height > 0 else {
            layouts = []
            needsDisplay = true
            return
        }

        layouts = blocks.enumerated().compactMap { idx, blk in
            let chars = Array(blk.text)
            guard !chars.isEmpty else { return nil }
            let rect = CGRect(
                x: imageRect.minX + blk.x * imageRect.width,
                y: imageRect.minY + blk.y * imageRect.height,
                width: max(8, blk.width * imageRect.width),
                height: max(10, blk.height * imageRect.height)
            )
            let stops = Self.computeCharStops(for: chars)
            return BlockLayout(blockIndex: idx, text: blk.text, chars: chars, rect: rect, charStops: stops)
        }
        needsDisplay = true
    }

    private static func computeCharStops(for chars: [Character]) -> [CGFloat] {
        var weights: [CGFloat] = []
        weights.reserveCapacity(chars.count)
        var total: CGFloat = 0
        for ch in chars {
            let w = charRelativeWidth(ch)
            weights.append(w)
            total += w
        }
        guard total > 0 else {
            return (0...chars.count).map { CGFloat($0) / CGFloat(max(1, chars.count)) }
        }
        var stops: [CGFloat] = [0]
        stops.reserveCapacity(chars.count + 1)
        var acc: CGFloat = 0
        for w in weights {
            acc += w
            stops.append(acc / total)
        }
        return stops
    }

    private static func charRelativeWidth(_ ch: Character) -> CGFloat {
        guard let scalar = ch.unicodeScalars.first else { return 0.55 }
        let v = scalar.value
        // CJK Unified Ideographs, Hiragana, Katakana, Hangul, Fullwidth punctuation
        if (0x2E80...0x9FFF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFF00...0xFFEF).contains(v) {
            return 1.0
        }
        if ch.isWhitespace { return 0.34 }
        switch ch {
        case "i", "l", "I", "1", ".", ",", ":", ";", "!", "|", "'", "`":
            return 0.32
        case "f", "j", "r", "t", "(", ")", "[", "]", "/", "\\", "-":
            return 0.42
        case "m", "w", "M", "W", "@", "%":
            return 0.82
        default:
            return ch.isUppercase ? 0.64 : 0.54
        }
    }

    private func hitLayout(at point: CGPoint, padding: CGFloat) -> BlockLayout? {
        for layout in layouts {
            if layout.rect.insetBy(dx: -padding, dy: -padding).contains(point) {
                return layout
            }
        }
        return nil
    }

    private func nearestTextPosition(at point: CGPoint) -> TextPosition? {
        guard !layouts.isEmpty else { return nil }
        if let direct = hitLayout(at: point, padding: 2) {
            return TextPosition(blockIndex: direct.blockIndex, charOffset: charOffset(in: direct, x: point.x))
        }

        // Find the line whose vertical band is closest, then horizontal distance.
        var best: BlockLayout = layouts[0]
        var bestScore = CGFloat.greatestFiniteMagnitude
        for layout in layouts {
            let dy: CGFloat
            if point.y < layout.rect.minY {
                dy = layout.rect.minY - point.y
            } else if point.y > layout.rect.maxY {
                dy = point.y - layout.rect.maxY
            } else {
                dy = 0
            }
            let dx: CGFloat
            if point.x < layout.rect.minX {
                dx = layout.rect.minX - point.x
            } else if point.x > layout.rect.maxX {
                dx = point.x - layout.rect.maxX
            } else {
                dx = 0
            }
            // Prioritize line-row proximity strongly so horizontal sweeps stay on the same line.
            let score = dy * 4.0 + dx
            if score < bestScore {
                bestScore = score
                best = layout
            }
        }

        if point.y < best.rect.minY && best.blockIndex == layouts.first?.blockIndex {
            return TextPosition(blockIndex: best.blockIndex, charOffset: 0)
        }
        if point.y > best.rect.maxY && best.blockIndex == layouts.last?.blockIndex {
            return TextPosition(blockIndex: best.blockIndex, charOffset: best.chars.count)
        }
        return TextPosition(blockIndex: best.blockIndex, charOffset: charOffset(in: best, x: point.x))
    }

    private func charOffset(in layout: BlockLayout, x: CGFloat) -> Int {
        guard layout.rect.width > 0 else { return 0 }
        let normX = min(max(0, (x - layout.rect.minX) / layout.rect.width), 1)
        var bestIdx = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (idx, stop) in layout.charStops.enumerated() {
            let dist = abs(stop - normX)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func wordRange(in chars: [Character], around offset: Int) -> Range<Int> {
        guard !chars.isEmpty else { return 0..<0 }
        let idx = min(max(0, offset), chars.count - 1)
        let target = chars[idx]
        if target.isWhitespace {
            return idx..<(idx + 1)
        }
        let isWordChar: (Character) -> Bool = { c in
            c.isLetter || c.isNumber || c == "_"
        }
        if !isWordChar(target) {
            return idx..<(idx + 1)
        }
        var lo = idx
        while lo > 0 && isWordChar(chars[lo - 1]) { lo -= 1 }
        var hi = idx + 1
        while hi < chars.count && isWordChar(chars[hi]) { hi += 1 }
        return lo..<hi
    }

    private func selectedText() -> String {
        guard let a = selectionAnchor, let b = selectionEnd, a != b else { return "" }
        let start = min(a, b)
        let end = max(a, b)

        var parts: [String] = []
        for layout in layouts {
            guard layout.blockIndex >= start.blockIndex && layout.blockIndex <= end.blockIndex else {
                continue
            }
            let lo = (layout.blockIndex == start.blockIndex) ? start.charOffset : 0
            let hi = (layout.blockIndex == end.blockIndex) ? end.charOffset : layout.chars.count
            let clampedLo = min(max(0, lo), layout.chars.count)
            let clampedHi = min(max(clampedLo, hi), layout.chars.count)
            guard clampedHi > clampedLo else { continue }
            parts.append(String(layout.chars[clampedLo..<clampedHi]))
        }
        return parts.joined(separator: "\n")
    }
}

enum ImageGeometry {
    static func aspectFitRect(imageSize: NSSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (container.width - w) / 2,
            y: (container.height - h) / 2,
            width: w,
            height: h
        )
    }
}
