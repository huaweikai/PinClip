import AppKit

/// Runs one-shot silent screenshot recognition jobs (QR, silent OCR, table OCR) off the main thread,
/// always deleting temporary PNG inputs and suppressing late UI feedback after shutdown.
final class CaptureRecognition {
    private let client: PinClipClient
    private let themeLocale: ThemeLocaleService
    private let onShowHud: (String, String, NSColor, NSRect) -> Void
    private let onRequestMemoryTrim: (TimeInterval) -> Void

    private var generation: UInt64 = 0
    private var isCancelled = false

    init(
        client: PinClipClient,
        themeLocale: ThemeLocaleService,
        onShowHud: @escaping (String, String, NSColor, NSRect) -> Void,
        onRequestMemoryTrim: @escaping (TimeInterval) -> Void
    ) {
        self.client = client
        self.themeLocale = themeLocale
        self.onShowHud = onShowHud
        self.onRequestMemoryTrim = onRequestMemoryTrim
    }

    func cancelAll() {
        isCancelled = true
        generation &+= 1
    }

    func recognizeQR(tempImagePath: String, screenFrame: NSRect) {
        let clientRef = client
        let taskGen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                try? FileManager.default.removeItem(atPath: tempImagePath)
            }
            do {
                let payloads = try clientRef.detectQrInImageFile(tempImagePath)
                let joined = payloads.joined(separator: "\n")
                DispatchQueue.main.async {
                    guard let self, !self.isCancelled, self.generation == taskGen else { return }
                    if joined.isEmpty {
                        self.onShowHud(
                            self.themeLocale.str(L10n.Capture.qrEmpty),
                            "exclamationmark.circle.fill",
                            DesignTokens.Theme.Status.warning.dynamic,
                            screenFrame
                        )
                    } else {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(joined, forType: .string)
                        PinMotion.haptic(.levelChange)
                        let preview = joined.count > 28 ? String(joined.prefix(27)) + "…" : joined
                        self.onShowHud(
                            "\(self.themeLocale.str(L10n.Capture.qrCopied)): \(preview)",
                            PinClipIcons.qrCode,
                            DesignTokens.Theme.Status.success.dynamic,
                            screenFrame
                        )
                    }
                    self.onRequestMemoryTrim(0.4)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, !self.isCancelled, self.generation == taskGen else { return }
                    self.onShowHud(
                        self.themeLocale.str(L10n.Capture.qrFailed),
                        "xmark.circle.fill",
                        DesignTokens.Theme.Status.danger.dynamic,
                        screenFrame
                    )
                    self.onRequestMemoryTrim(0.4)
                }
            }
        }
    }

    func recognizeSilentOCR(tempImagePath: String, screenFrame: NSRect) {
        let clientRef = client
        let taskGen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                try? FileManager.default.removeItem(atPath: tempImagePath)
            }
            do {
                let blocks = try clientRef.ocrImageFile(tempImagePath, detailed: false)
                let joined = blocks.map(\.text).joined(separator: "\n")
                DispatchQueue.main.async {
                    guard let self, !self.isCancelled, self.generation == taskGen else { return }
                    if blocks.isEmpty || joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.onShowHud(
                            self.themeLocale.str(L10n.Pin.ocrEmpty),
                            "exclamationmark.circle.fill",
                            DesignTokens.Theme.Status.warning.dynamic,
                            screenFrame
                        )
                    } else {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(joined, forType: .string)
                        PinMotion.haptic(.levelChange)
                        self.onShowHud(
                            "\(self.themeLocale.str(L10n.Capture.ocrCopiedPrefix))\(blocks.count)\(self.themeLocale.str(L10n.Capture.ocrCopiedSuffix))",
                            "checkmark.circle.fill",
                            DesignTokens.Theme.Status.success.dynamic,
                            screenFrame
                        )
                    }
                    self.onRequestMemoryTrim(0.4)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, !self.isCancelled, self.generation == taskGen else { return }
                    self.onShowHud(
                        self.themeLocale.str(L10n.Pin.toastOcrFailed),
                        "xmark.circle.fill",
                        DesignTokens.Theme.Status.danger.dynamic,
                        screenFrame
                    )
                    self.onRequestMemoryTrim(0.4)
                }
            }
        }
    }

    func recognizeTableOCR(tempImagePath: String, format: PinTableExportFormat, screenFrame: NSRect) {
        let clientRef = client
        let taskGen = generation
        let formatLabel = format == .tsv ? "TSV" : "Markdown"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                try? FileManager.default.removeItem(atPath: tempImagePath)
            }
            do {
                let table = try clientRef.ocrTableFromImageFile(tempImagePath)
                let output = format == .tsv ? table.tsv : table.markdown
                DispatchQueue.main.async {
                    guard let self, !self.isCancelled, self.generation == taskGen else { return }
                    if table.rows == 0 || output.isEmpty {
                        self.onShowHud(
                            self.themeLocale.str(L10n.Pin.tableEmpty),
                            "exclamationmark.circle.fill",
                            DesignTokens.Theme.Status.warning.dynamic,
                            screenFrame
                        )
                    } else {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(output, forType: .string)
                        PinMotion.haptic(.levelChange)
                        self.onShowHud(
                            "\(self.themeLocale.str(L10n.Pin.tableCopiedPrefix))\(table.rows)×\(table.cols) (\(formatLabel))",
                            "checkmark.circle.fill",
                            DesignTokens.Theme.Status.success.dynamic,
                            screenFrame
                        )
                    }
                    self.onRequestMemoryTrim(0.4)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, !self.isCancelled, self.generation == taskGen else { return }
                    self.onShowHud(
                        self.themeLocale.str(L10n.Pin.toastOcrFailed),
                        "xmark.circle.fill",
                        DesignTokens.Theme.Status.danger.dynamic,
                        screenFrame
                    )
                    self.onRequestMemoryTrim(0.4)
                }
            }
        }
    }
}
