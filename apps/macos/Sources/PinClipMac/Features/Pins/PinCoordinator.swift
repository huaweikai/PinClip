import AppKit
import ImageIO
import UniformTypeIdentifiers

protocol PinImagePanelManaging: AnyObject {
    func start(hidden: Bool)
    func setHidden(_ hidden: Bool)
    func setClickThrough(_ enabled: Bool)
    func refreshPlugins()
    func closeAndCleanup()
}

protocol PinTextPanelManaging: AnyObject {
    func start(hidden: Bool)
    func setHidden(_ hidden: Bool)
    func setClickThrough(_ enabled: Bool)
    func closeAndCleanup()
}

extension PinPanelController: PinImagePanelManaging {}
extension TextPinPanelController: PinTextPanelManaging {}

/// Owns all active image and text pins, visibility toggle, click-through state,
/// and deterministic temporary-file ownership transfer.
final class PinCoordinator {
    typealias ImagePinFactory = (
        _ id: UUID,
        _ imagePath: String,
        _ isOwnedTempFile: Bool,
        _ anchorScreenRect: NSRect?,
        _ initialMode: PinInitialMode,
        _ onClickThroughChanged: @escaping (UUID, Bool) -> Void,
        _ onAnnotate: @escaping (UUID, String) -> Void,
        _ onClose: @escaping (UUID) -> Void
    ) -> PinImagePanelManaging?

    typealias TextPinFactory = (
        _ id: UUID,
        _ text: String,
        _ isCode: Bool,
        _ onClickThroughChanged: @escaping (UUID, Bool) -> Void,
        _ onClose: @escaping (UUID) -> Void
    ) -> PinTextPanelManaging

    private let themeLocale: ThemeLocaleService
    private let onAnnotate: (UUID, String) -> Void
    private let onSummaryChanged: () -> Void
    private let onShowHud: (String, String, NSColor) -> Void
    private let onRequestMemoryTrim: () -> Void
    private let makeImagePin: ImagePinFactory
    private let makeTextPin: TextPinFactory

    private var pinControllers: [UUID: PinImagePanelManaging] = [:]
    private var textPinControllers: [UUID: PinTextPanelManaging] = [:]
    private var clickThroughPinIds: Set<UUID> = []
    private(set) var areHidden = false
    private var isShuttingDown = false

    var totalCount: Int { pinControllers.count + textPinControllers.count }
    var clickThroughCount: Int { clickThroughPinIds.count }

    convenience init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        onAnnotate: @escaping (UUID, String) -> Void,
        onSummaryChanged: @escaping () -> Void,
        onShowHud: @escaping (String, String, NSColor) -> Void,
        onRequestMemoryTrim: @escaping () -> Void
    ) {
        self.init(
            themeLocale: themeLocale,
            onAnnotate: onAnnotate,
            onSummaryChanged: onSummaryChanged,
            onShowHud: onShowHud,
            onRequestMemoryTrim: onRequestMemoryTrim,
            makeImagePin: { id, imagePath, isOwnedTempFile, anchorScreenRect, initialMode, onClickThroughChanged, onAnnotate, onClose in
                PinPanelController(
                    id: id,
                    client: client,
                    locale: themeLocale,
                    imagePath: imagePath,
                    isOwnedTempFile: isOwnedTempFile,
                    anchorScreenRect: anchorScreenRect,
                    initialMode: initialMode,
                    onClickThroughChanged: onClickThroughChanged,
                    onAnnotate: onAnnotate,
                    onClose: onClose
                )
            },
            makeTextPin: { id, text, isCode, onClickThroughChanged, onClose in
                TextPinPanelController(
                    id: id,
                    text: text,
                    isCode: isCode,
                    locale: themeLocale,
                    onClickThroughChanged: onClickThroughChanged,
                    onClose: onClose
                )
            }
        )
    }

    init(
        themeLocale: ThemeLocaleService,
        onAnnotate: @escaping (UUID, String) -> Void,
        onSummaryChanged: @escaping () -> Void,
        onShowHud: @escaping (String, String, NSColor) -> Void,
        onRequestMemoryTrim: @escaping () -> Void,
        makeImagePin: @escaping ImagePinFactory,
        makeTextPin: @escaping TextPinFactory
    ) {
        self.themeLocale = themeLocale
        self.onAnnotate = onAnnotate
        self.onSummaryChanged = onSummaryChanged
        self.onShowHud = onShowHud
        self.onRequestMemoryTrim = onRequestMemoryTrim
        self.makeImagePin = makeImagePin
        self.makeTextPin = makeTextPin
    }

    /// Accepts an image file and opens a new Pin panel.
    /// Returns `true` when ownership transfers to the created panel, or `false` on init failure/shutdown.
    /// When `deleteTempFileOnInitFailure` is `false` (e.g. scroll capture retry), failed handoff leaves the file intact.
    @discardableResult
    func acceptImage(
        imagePath: String,
        isOwnedTempFile: Bool,
        anchorScreenRect: NSRect? = nil,
        initialMode: PinInitialMode = .pin,
        deleteTempFileOnInitFailure: Bool = true
    ) -> Bool {
        guard !isShuttingDown else {
            if isOwnedTempFile && deleteTempFileOnInitFailure {
                try? FileManager.default.removeItem(atPath: imagePath)
            }
            return false
        }

        let id = UUID()
        guard let pin = makeImagePin(
            id,
            imagePath,
            isOwnedTempFile,
            anchorScreenRect,
            initialMode,
            { [weak self] pinId, enabled in
                self?.handleClickThroughChanged(id: pinId, enabled: enabled)
            },
            { [weak self] pinId, sourcePath in
                self?.onAnnotate(pinId, sourcePath)
            },
            { [weak self] closedId in
                guard let self else { return }
                self.pinControllers[closedId] = nil
                self.handleClickThroughChanged(id: closedId, enabled: false)
                if self.pinControllers.isEmpty && self.textPinControllers.isEmpty {
                    self.areHidden = false
                }
                if !self.isShuttingDown {
                    self.onSummaryChanged()
                    self.onRequestMemoryTrim()
                }
            }
        ) else {
            if isOwnedTempFile && deleteTempFileOnInitFailure {
                try? FileManager.default.removeItem(atPath: imagePath)
            }
            return false
        }

        pinControllers[id] = pin
        pin.start(hidden: areHidden)
        onSummaryChanged()
        return true
    }

    func openClipboardImageTranslation(imagePath: String) {
        guard !isShuttingDown else { return }
        let fileManager = FileManager.default
        let snapshot = fileManager.temporaryDirectory.appendingPathComponent("pinclip_pin_\(UUID().uuidString).png")
        do {
            try fileManager.copyItem(at: URL(fileURLWithPath: imagePath), to: snapshot)
            acceptImage(imagePath: snapshot.path, isOwnedTempFile: true, initialMode: .translate)
        } catch {
            try? fileManager.removeItem(at: snapshot)
            onShowHud(
                themeLocale.str(L10n.Pin.toastTranslateFailed),
                "exclamationmark.triangle.fill",
                DesignTokens.Theme.Status.danger.dynamic
            )
        }
    }

    func openTextPin(text: String, isCode: Bool) {
        guard !isShuttingDown else { return }
        let id = UUID()
        let controller = makeTextPin(
            id,
            text,
            isCode,
            { [weak self] pinId, enabled in
                self?.handleClickThroughChanged(id: pinId, enabled: enabled)
            },
            { [weak self] closedId in
                guard let self else { return }
                self.textPinControllers[closedId] = nil
                self.handleClickThroughChanged(id: closedId, enabled: false)
                if self.pinControllers.isEmpty && self.textPinControllers.isEmpty {
                    self.areHidden = false
                }
                if !self.isShuttingDown {
                    self.onSummaryChanged()
                    self.onRequestMemoryTrim()
                }
            }
        )
        textPinControllers[id] = controller
        controller.start(hidden: areHidden)
        onSummaryChanged()
    }

    func toggleAllVisibility() {
        guard !isShuttingDown else { return }
        guard totalCount > 0 else {
            areHidden = false
            onSummaryChanged()
            return
        }
        areHidden.toggle()
        for (_, pin) in pinControllers {
            pin.setHidden(areHidden)
        }
        for (_, textPin) in textPinControllers {
            textPin.setHidden(areHidden)
        }
        onSummaryChanged()
    }

    func unlockAllClickThrough() {
        guard !isShuttingDown else { return }
        let ids = clickThroughPinIds
        for id in ids {
            pinControllers[id]?.setClickThrough(false)
            textPinControllers[id]?.setClickThrough(false)
        }
        clickThroughPinIds.removeAll()
        onSummaryChanged()
    }

    func pinCurrentClipboard() {
        guard !isShuttingDown else { return }
        let pb = NSPasteboard.general
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "bmp", "tiff", "tif", "heic"]

        // 1. Check copied file URLs first so Finder file icons (TIFF) don't shadow actual image files
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            if let first = urls.first,
               imageExts.contains(first.pathExtension.lowercased()),
               let nsImg = NSImage(contentsOf: first),
               let pngPath = Self.writeNSImageToTempPNG(nsImg) {
                acceptImage(imagePath: pngPath, isOwnedTempFile: true)
                return
            }
        } else if let nsImg = NSImage(pasteboard: pb),
                  let pngPath = Self.writeNSImageToTempPNG(nsImg) {
            // 2. Direct image on clipboard (PNG / TIFF / NSImage)
            acceptImage(imagePath: pngPath, isOwnedTempFile: true)
            return
        }

        // 3. Non-empty text on clipboard -> Text Pin
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let isCode = text.contains("\n") && (
                text.contains("{")
                    || text.contains("func ")
                    || text.contains("const ")
                    || text.contains("def ")
                    || text.contains("SELECT ")
            )
            openTextPin(text: text, isCode: isCode)
            return
        }

        // 4. Empty clipboard feedback
        onShowHud(
            themeLocale.str(L10n.Pin.clipboardEmpty),
            "exclamationmark.circle.fill",
            DesignTokens.Theme.Status.warning.dynamic
        )
    }

    func refreshPlugins() {
        for pin in pinControllers.values {
            pin.refreshPlugins()
        }
    }

    func shutdown() {
        isShuttingDown = true
        for pin in Array(pinControllers.values) {
            pin.closeAndCleanup()
        }
        pinControllers.removeAll()
        for textPin in Array(textPinControllers.values) {
            textPin.closeAndCleanup()
        }
        textPinControllers.removeAll()
        clickThroughPinIds.removeAll()
        areHidden = false
    }

    private func handleClickThroughChanged(id: UUID, enabled: Bool) {
        let changed: Bool
        if enabled {
            changed = clickThroughPinIds.insert(id).inserted
        } else {
            changed = clickThroughPinIds.remove(id) != nil
        }
        if changed && !isShuttingDown {
            onSummaryChanged()
        }
    }

    private static func writeNSImageToTempPNG(_ image: NSImage) -> String? {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        let tmpPath = NSTemporaryDirectory()
            + "pinclip_cb_pin_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png"
        let url = URL(fileURLWithPath: tmpPath)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return tmpPath
    }
}
