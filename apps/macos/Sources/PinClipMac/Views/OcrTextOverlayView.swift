import AppKit
import SwiftUI

/// Lightweight selectable OCR overlay that positions transparent/tinted selectable text boxes
/// directly over an aspect-fit image rect — shared across Editor, Pin, and Translate windows.
struct OcrTextOverlayView: View {
    let blocks: [OcrBlock]
    let imageRect: CGRect
    var showSelectionHighlight: Bool = true
    var isChinese: Bool = true
    var onCopyBlock: ((String) -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, blk in
                let w = max(20, blk.width * imageRect.width)
                let h = max(14, blk.height * imageRect.height)
                let cx = imageRect.minX + (blk.x + blk.width / 2) * imageRect.width
                let cy = imageRect.minY + (blk.y + blk.height / 2) * imageRect.height

                SelectableOcrTextField(
                    text: blk.text,
                    fontSize: max(9, min(h * 0.78, 28)),
                    showHighlight: showSelectionHighlight
                )
                .frame(width: w, height: h)
                .position(x: cx, y: cy)
                .pinStaggerReveal(index: idx, maxAnimated: 20, yOffset: 3)
                .contextMenu {
                    Button(L10n.Common.copy.resolve(isChinese: isChinese)) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(blk.text, forType: .string)
                        PinMotion.haptic(.generic)
                        onCopyBlock?(blk.text)
                    }
                }
            }
        }
    }
}

/// AppKit-backed transparent selectable text label so users can drag-select partial substrings
/// and press ⌘C natively (far more reliable than SwiftUI Text inside floating NSPanels).
private struct SelectableOcrTextField: NSViewRepresentable {
    let text: String
    let fontSize: CGFloat
    let showHighlight: Bool

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.isEditable = false
        field.isSelectable = true
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = showHighlight
            ? NSColor.systemBlue.withAlphaComponent(0.14)
            : NSColor.clear
        field.textColor = NSColor.clear
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        field.lineBreakMode = .byClipping
        field.maximumNumberOfLines = 1
        field.wantsLayer = true
        field.layer?.cornerRadius = 3
        field.layer?.borderWidth = showHighlight ? 0.75 : 0
        field.layer?.borderColor = showHighlight
            ? NSColor.systemBlue.withAlphaComponent(0.45).cgColor
            : nil
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        nsView.backgroundColor = showHighlight
            ? NSColor.systemBlue.withAlphaComponent(0.14)
            : NSColor.clear
        nsView.layer?.borderWidth = showHighlight ? 0.75 : 0
        nsView.layer?.borderColor = showHighlight
            ? NSColor.systemBlue.withAlphaComponent(0.45).cgColor
            : nil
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
