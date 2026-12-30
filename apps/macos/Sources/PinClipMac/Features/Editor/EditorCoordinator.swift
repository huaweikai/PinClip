import AppKit

protocol EditorWindowManaging: AnyObject {
    func show()
    func closeAndCleanup()
}

extension EditorWindowController: EditorWindowManaging {}

/// Owns active screenshot editor drafts, reusing an open draft per source pin ID
/// while isolating clipboard-origin edits on independent temporary copies.
final class EditorCoordinator {
    typealias EditorFactory = (
        _ pngPath: String,
        _ isOwnedTempFile: Bool,
        _ onPin: @escaping (String, Bool) -> Void,
        _ onTranslate: @escaping (String, Bool) -> Void,
        _ onClose: @escaping () -> Void
    ) -> EditorWindowManaging?

    private let themeLocale: ThemeLocaleService
    private let onPin: (String, Bool) -> Void
    private let onTranslate: (String, Bool) -> Void
    private let onShowHud: (String, String, NSColor) -> Void
    private let onRequestMemoryTrim: () -> Void
    private let makeEditor: EditorFactory

    private var editorsByPin: [UUID: EditorWindowManaging] = [:]
    private var isShuttingDown = false

    var activeCount: Int { editorsByPin.count }

    convenience init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        onPin: @escaping (String, Bool) -> Void,
        onTranslate: @escaping (String, Bool) -> Void,
        onShowHud: @escaping (String, String, NSColor) -> Void,
        onRequestMemoryTrim: @escaping () -> Void
    ) {
        self.init(
            themeLocale: themeLocale,
            onPin: onPin,
            onTranslate: onTranslate,
            onShowHud: onShowHud,
            onRequestMemoryTrim: onRequestMemoryTrim,
            makeEditor: { pngPath, isOwnedTempFile, onPin, onTranslate, onClose in
                EditorWindowController(
                    client: client,
                    locale: themeLocale,
                    pngPath: pngPath,
                    isOwnedTempFile: isOwnedTempFile,
                    onPin: onPin,
                    onTranslate: onTranslate,
                    onClose: onClose
                )
            }
        )
    }

    init(
        themeLocale: ThemeLocaleService,
        onPin: @escaping (String, Bool) -> Void,
        onTranslate: @escaping (String, Bool) -> Void,
        onShowHud: @escaping (String, String, NSColor) -> Void,
        onRequestMemoryTrim: @escaping () -> Void,
        makeEditor: @escaping EditorFactory
    ) {
        self.themeLocale = themeLocale
        self.onPin = onPin
        self.onTranslate = onTranslate
        self.onShowHud = onShowHud
        self.onRequestMemoryTrim = onRequestMemoryTrim
        self.makeEditor = makeEditor
    }

    func openForClipboardImage(imagePath: String) {
        openForPin(pinId: UUID(), imagePath: imagePath)
    }

    func openForPin(pinId: UUID, imagePath: String) {
        guard !isShuttingDown else { return }
        if let editor = editorsByPin[pinId] {
            editor.show()
            return
        }

        let tmpPath = NSTemporaryDirectory()
            + "pinclip_pin_edit_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
        do {
            try FileManager.default.copyItem(atPath: imagePath, toPath: tmpPath)
        } catch {
            onShowHud(
                themeLocale.str(L10n.Pin.toastEditFailed),
                "exclamationmark.triangle.fill",
                DesignTokens.Theme.Status.danger.dynamic
            )
            return
        }

        guard let controller = makeEditor(
            tmpPath,
            true,
            onPin,
            onTranslate,
            { [weak self] in
                guard let self else { return }
                self.editorsByPin[pinId] = nil
                if !self.isShuttingDown {
                    self.onRequestMemoryTrim()
                }
            }
        ) else {
            try? FileManager.default.removeItem(atPath: tmpPath)
            return
        }

        editorsByPin[pinId] = controller
        controller.show()
    }

    func shutdown() {
        isShuttingDown = true
        for editor in Array(editorsByPin.values) {
            editor.closeAndCleanup()
        }
        editorsByPin.removeAll()
    }
}
