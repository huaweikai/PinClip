import AppKit
import Foundation

struct PinCallbacks {
    let onZoomChanged: (_ zoom: CGFloat) -> Void
    let onOpacityChanged: (_ alpha: CGFloat) -> Void
    let onClickThroughChanged: (_ enabled: Bool) -> Void
    let onTranslate: (_ pngPath: String, _ isOwnedTempFile: Bool) -> Void
    let onClose: () -> Void
}

final class PinViewModel: ObservableObject {
    @Published private(set) var zoom: CGFloat = 1.0
    @Published private(set) var isSemiTransparent: Bool = false
    @Published private(set) var isClickThrough: Bool = false
    @Published private(set) var isOcrActive: Bool = false
    @Published private(set) var isOcrLoading: Bool = false
    @Published private(set) var ocrBlocks: [OcrBlock] = []
    @Published private(set) var toastText: String?
    @Published private(set) var toastIcon: String?
    @Published private(set) var toastIsError: Bool = false
    @Published private(set) var copySuccessCounter: Int = 0
    @Published var isFocused: Bool = true
    @Published var isDragging: Bool = false

    let image: NSImage
    let imagePath: String
    let minZoom: CGFloat
    let maxZoom: CGFloat = 3.0

    private let ownsTempFile: Bool
    private let client: PinClipClient
    private let locale: ThemeLocaleService
    private let callbacks: PinCallbacks
    private var cachedOcrBlocks: [OcrBlock]?
    private var toastClearWorkItem: DispatchWorkItem?
    private var autoDimmedForClickThrough = false

    init(
        client: PinClipClient,
        locale: ThemeLocaleService,
        image: NSImage,
        imagePath: String,
        minZoom: CGFloat,
        isOwnedTempFile: Bool,
        callbacks: PinCallbacks
    ) {
        self.client = client
        self.locale = locale
        self.image = image
        self.imagePath = imagePath
        self.minZoom = minZoom
        self.ownsTempFile = isOwnedTempFile
        self.callbacks = callbacks
    }

    deinit {
        toastClearWorkItem?.cancel()
        if ownsTempFile {
            try? FileManager.default.removeItem(atPath: imagePath)
        }
    }

    func adjustZoom(deltaY: CGFloat) {
        let step: CGFloat = deltaY > 0 ? 0.08 : -0.08
        let next = min(max(zoom + step, minZoom), maxZoom)
        guard abs(next - zoom) >= 0.001 else { return }
        zoom = next
        callbacks.onZoomChanged(next)
        showToast("\(Int(round(next * 100)))%")
    }

    func resetZoom() {
        zoom = 1.0
        callbacks.onZoomChanged(1.0)
        showToast("100%")
    }

    func toggleOpacity() {
        autoDimmedForClickThrough = false
        isSemiTransparent.toggle()
        let alpha: CGFloat = isSemiTransparent ? 0.62 : 1.0
        callbacks.onOpacityChanged(alpha)
        showToast(isSemiTransparent ? "62%" : "100%")
    }

    func toggleClickThrough() {
        setClickThrough(!isClickThrough)
    }

    func setClickThrough(_ enabled: Bool) {
        guard isClickThrough != enabled else { return }
        isClickThrough = enabled
        if enabled {
            if !isSemiTransparent {
                isSemiTransparent = true
                autoDimmedForClickThrough = true
                callbacks.onOpacityChanged(0.62)
            }
        } else if autoDimmedForClickThrough {
            autoDimmedForClickThrough = false
            isSemiTransparent = false
            callbacks.onOpacityChanged(1.0)
        }
        callbacks.onClickThroughChanged(enabled)
        showToast(
            locale.str(enabled ? L10n.Pin.clickThroughOn : L10n.Pin.clickThroughOff),
            icon: PinClipIcons.clickThrough
        )
    }

    func toggleOcr() {
        if isOcrActive {
            isOcrActive = false
            return
        }
        if let cached = cachedOcrBlocks {
            ocrBlocks = cached
            isOcrActive = true
            showToast("OCR: \(cached.count)")
            return
        }
        guard !isOcrLoading else { return }
        isOcrLoading = true
        showToast(locale.str(L10n.Translate.loadingOcrShort), icon: PinClipIcons.ocrTranslate)
        let clientRef = client
        let path = imagePath

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let blocks = try clientRef.ocrImageFile(path)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isOcrLoading = false
                    self.cachedOcrBlocks = blocks
                    self.ocrBlocks = blocks
                    self.isOcrActive = true
                    self.showToast("OCR: \(blocks.count)", icon: "checkmark.circle.fill")
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isOcrLoading = false
                    self.showToast(self.locale.str(L10n.Pin.toastOcrFailed), icon: "exclamationmark.triangle.fill", isError: true)
                }
            }
        }
    }

    func copyImage() {
        do {
            try client.copyImageFileToClipboard(imagePath)
            copySuccessCounter &+= 1
            showToast(locale.str(L10n.Pin.toastCopied), icon: "checkmark.circle.fill")
        } catch {
            showToast(locale.str(L10n.Pin.toastCopyFailed), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    func saveToDesktop() {
        do {
            _ = try client.saveImageFileToDesktop(imagePath)
            PinMotion.haptic(.generic)
            showToast(locale.str(L10n.Pin.toastSaved), icon: "checkmark.circle.fill")
        } catch {
            showToast(locale.str(L10n.Pin.toastSaveFailed), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    func sendToTranslate() {
        let copyURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pinclip_pin_tr_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6)).png")
        do {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: imagePath), to: copyURL)
            callbacks.onTranslate(copyURL.path, true)
        } catch {
            showToast(locale.str(L10n.Pin.toastTranslateFailed), icon: "exclamationmark.triangle.fill", isError: true)
        }
    }

    func close() {
        callbacks.onClose()
    }

    private func showToast(_ text: String, icon: String? = nil, isError: Bool = false) {
        toastClearWorkItem?.cancel()
        toastText = text
        toastIcon = icon
        toastIsError = isError
        let work = DispatchWorkItem { [weak self] in
            self?.toastText = nil
            self?.toastIcon = nil
            self?.toastIsError = false
        }
        toastClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }
}
